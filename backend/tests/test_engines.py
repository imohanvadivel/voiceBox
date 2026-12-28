"""Engine tests.

Fast tests (default) never load model weights. The end-to-end test downloads small
real models and is opt-in:

    HF_HOME=<repo>/.hf-dev python -m pytest backend/tests/test_engines.py -m slow -s
"""

from __future__ import annotations

import difflib
import os
import re
import sys
import time
from pathlib import Path

import numpy as np
import pytest

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))

from voicebox_backend import engines  # noqa: E402
from voicebox_backend.engines import base, kokoro_engine, transformers_tts, whisper_engine  # noqa: E402

KOKORO = {"id": "hexgrad/Kokoro-82M", "engine": "kokoro"}
MMS = {"id": "facebook/mms-tts-eng", "engine": "vits"}
WHISPER_TINY = {"id": "openai/whisper-tiny", "engine": "whisper"}

SENTENCE = "The quick brown fox jumps over the lazy dog. Local speech synthesis is working."


# =============================================================================== fast tests


def test_unsupported_engine_raises():
    with pytest.raises(ValueError):
        engines.get_engine({"id": "x/y", "engine": None})
    with pytest.raises(ValueError):
        engines.get_engine({"id": "x/y", "engine": "coqui"})


def test_kokoro_voice_parsing():
    assert kokoro_engine.voice_info("af_heart") == {
        "id": "af_heart", "name": "Heart", "language": "en-us", "gender": "female"}
    assert kokoro_engine.voice_info("bm_george")["language"] == "en-gb"
    assert kokoro_engine.voice_info("bm_george")["gender"] == "male"
    assert kokoro_engine.voice_info("zf_xiaoxiao")["language"] == "zh"


def test_list_voices_without_loading():
    voices, default = engines.list_voices(KOKORO)
    ids = [v["id"] for v in voices]
    assert default == "af_heart" and ids[0] == "af_heart"
    assert len(ids) >= 50 and len(set(ids)) == len(ids)
    assert all({"id", "name", "language", "gender"} <= v.keys() for v in voices)

    voices, default = engines.list_voices({"id": "suno/bark-small", "engine": "bark"})
    assert default == "v2/en_speaker_6" and len(voices) == 130

    voices, default = engines.list_voices({"id": "microsoft/speecht5_tts", "engine": "speecht5"})
    assert default == "slt" and len(voices) >= 5

    assert engines.list_voices(MMS) == ([], None)
    assert engines.list_voices(WHISPER_TINY) == ([], None)
    assert engines.loaded_model_ids() == []


def test_split_sentences():
    text = "Hello there. " * 50 + "A" * 30
    chunks = transformers_tts.split_sentences(text, 100)
    assert all(len(c) <= 100 for c in chunks)
    assert "".join(chunks).replace(" ", "") == text.replace(" ", "")
    assert transformers_tts.split_sentences("   ", 100) == []
    long_word_chunks = transformers_tts.split_sentences("x" * 250, 100)
    assert "".join(long_word_chunks) == "x" * 250


def test_audio_helpers():
    stereo = np.stack([np.ones(10), -np.ones(10)]) * 3
    mono = base.to_mono_float32(stereo)
    assert mono.shape == (10,) and mono.dtype == np.float32
    assert np.all(np.abs(mono) <= 1.0)
    tone = np.sin(np.linspace(0, 2000 * np.pi, 24000)).astype(np.float32)
    for speed in (0.5, 1.5, 2.0):
        stretched = base.apply_speed(tone, speed)
        assert stretched.size == round(tone.size / speed)
        assert stretched.dtype == np.float32 and np.isfinite(stretched).all()
        peak_hz = np.argmax(np.abs(np.fft.rfft(stretched))) * 24000 / stretched.size
        assert abs(peak_hz - 1000) < 3
    downsampled = base.resample(tone, 24000, 16000)
    assert downsampled.shape == (16000,) and downsampled.dtype == np.float32
    assert np.argmax(np.abs(np.fft.rfft(downsampled))) == 1000
    assert base.apply_speed(tone, 1.0) is tone


@pytest.mark.parametrize("frames,speed", [(69, 1.15), (84, 1.4), (42, 0.7)])
def test_speed_at_fractional_frame_boundary(frames, speed):
    tone = np.sin(np.arange((frames - 1) * 512) * 2 * np.pi * 440 / 16000).astype(np.float32)
    stretched = base.apply_speed(tone, speed)
    assert stretched.size == round(tone.size / speed)
    peak_hz = np.argmax(np.abs(np.fft.rfft(stretched))) * 16000 / stretched.size
    assert abs(peak_hz - 440) < 3


def test_merge_words():
    words = [{"start": 0.0, "end": 0.3, "text": "hi"}, {"start": 0.35, "end": 0.6, "text": "there"},
             {"start": 2.0, "end": 2.4, "text": "again"}]
    merged = whisper_engine._merge_words(words)
    assert [m["text"] for m in merged] == ["hi there", "again"]


class _FakeEngine(base.TTSEngine):
    loads = 0

    def load(self):
        type(self).loads += 1
        self.weights = object()

    def synthesize(self, text, voice=None, speed=1.0, language=None):
        return np.zeros(10, np.float32), 16000


def test_lru_cache(monkeypatch):
    monkeypatch.setattr(engines, "_engine_factory", lambda name: _FakeEngine)
    monkeypatch.setattr(engines, "ENGINE_NAMES", engines.ENGINE_NAMES)
    engines.unload_all()
    try:
        a = engines.get_engine({"id": "a", "engine": "vits"})
        assert engines.get_engine({"id": "a", "engine": "vits"}) is a
        engines.get_engine({"id": "b", "engine": "vits"})
        engines.get_engine({"id": "a", "engine": "vits"})  # a becomes most recent
        engines.get_engine({"id": "c", "engine": "vits"})  # evicts b
        assert engines.loaded_model_ids() == ["a", "c"]
        assert engines.unload("a") and not engines.unload("a")
        assert a.weights is None
        assert _FakeEngine.loads == 3
    finally:
        engines.unload_all()
    assert engines.loaded_model_ids() == []


def test_device_fallback(monkeypatch):
    class Flaky(_FakeEngine):
        def synthesize(self, text, voice=None, speed=1.0, language=None):
            def run():
                if self.device != "cpu":
                    raise NotImplementedError("op not implemented for 'MPS'")
                return np.zeros(5, np.float32)
            return self._run_with_fallback(run), 16000

    eng = Flaky({"id": "f", "engine": "vits"})
    eng.device = "mps"
    eng.load()
    audio, _ = eng.synthesize("x")
    assert eng.device == "cpu" and audio.size == 5


# =============================================================================== slow end-to-end


def _normalise(text: str) -> str:
    return " ".join(re.sub(r"[^a-z0-9 ]+", " ", text.lower()).split())


@pytest.mark.slow
def test_end_to_end_real_models(request, monkeypatch):
    # Opt-in: only runs with `-m slow` (or VOICEBOX_SLOW_TESTS=1).
    if "slow" not in (request.config.getoption("-m") or "") and not os.environ.get("VOICEBOX_SLOW_TESTS"):
        pytest.skip("slow end-to-end test; run with -m slow")
    hf_home = os.environ.get("HF_HOME") or str(BACKEND.parent / ".hf-dev")
    monkeypatch.setenv("HF_HOME", hf_home)
    # huggingface_hub freezes its cache dir / offline flag at import time; when other tests
    # imported it first under a temporary HF_HOME (+ offline), point it back at the real cache.
    from huggingface_hub import constants as hf_constants

    monkeypatch.setattr(hf_constants, "HF_HOME", hf_home)
    monkeypatch.setattr(hf_constants, "HF_HUB_CACHE", os.path.join(hf_home, "hub"))
    monkeypatch.setattr(hf_constants, "HF_HUB_OFFLINE", False)
    monkeypatch.delenv("HF_HUB_OFFLINE", raising=False)
    engines.unload_all()
    timings: dict[str, float] = {}
    try:
        # --- Kokoro
        t = time.perf_counter()
        kokoro = engines.get_engine(KOKORO)
        timings["kokoro load"] = time.perf_counter() - t
        t = time.perf_counter()
        k_audio, k_sr = kokoro.synthesize(SENTENCE, voice="af_heart")
        timings["kokoro synth"] = time.perf_counter() - t
        assert k_sr == 24000 and k_audio.dtype == np.float32 and k_audio.ndim == 1
        assert k_audio.size / k_sr > 2.0 and np.abs(k_audio).max() <= 1.0
        fast, _ = kokoro.synthesize("Testing the speed control.", voice="am_michael", speed=1.5)
        assert fast.size > 0

        # --- MMS (VITS)
        t = time.perf_counter()
        mms = engines.get_engine(MMS)
        timings["mms load"] = time.perf_counter() - t
        t = time.perf_counter()
        m_audio, m_sr = mms.synthesize(SENTENCE)
        timings["mms synth"] = time.perf_counter() - t
        assert m_sr == 16000 and m_audio.size / m_sr > 2.0 and np.abs(m_audio).max() <= 1.0

        # --- Whisper tiny transcribes the Kokoro output (evicts Kokoro: max 2 loaded)
        t = time.perf_counter()
        whisper = engines.get_engine(WHISPER_TINY)
        timings["whisper load"] = time.perf_counter() - t
        assert engines.loaded_model_ids() == [MMS["id"], WHISPER_TINY["id"]]
        t = time.perf_counter()
        result = whisper.transcribe(k_audio, k_sr, timestamps=True)
        timings["whisper transcribe"] = time.perf_counter() - t
        heard = _normalise(result["text"])
        ratio = difflib.SequenceMatcher(None, heard, _normalise(SENTENCE)).ratio()
        print(f"\nwhisper heard: {result['text']!r} (similarity {ratio:.2f}, language {result['language']})")
        assert ratio > 0.75, result
        assert result["language"] == "en"
        assert result["segments"] and all(s["end"] >= s["start"] for s in result["segments"])

        # also MMS output, without timestamps
        result2 = whisper.transcribe(m_audio, m_sr)
        print(f"whisper heard (mms): {result2['text']!r}")
        ratio2 = difflib.SequenceMatcher(None, _normalise(result2["text"]), _normalise(SENTENCE)).ratio()
        assert ratio2 > 0.6 and result2["segments"] == [], result2
    finally:
        engines.unload_all()
        print("timings: " + ", ".join(f"{k}={v:.2f}s" for k, v in timings.items()))
        print("device:", base.preferred_device())
