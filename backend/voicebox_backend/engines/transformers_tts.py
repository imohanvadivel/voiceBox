"""Hugging Face `transformers` text-to-speech engines.

- `VitsEngine`        VITS / MMS (`VitsModel`), e.g. facebook/mms-tts-eng, kakao-enterprise/vits-ljs
- `SpeechT5Engine`    microsoft/speecht5_tts + microsoft/speecht5_hifigan + CMU ARCTIC x-vectors
- `BarkEngine`        suno/bark, suno/bark-small with v2 voice presets
- `PipelineTTSEngine` generic `pipeline("text-to-speech")`, best effort
"""

from __future__ import annotations

import io
import logging
import re
import threading
import zipfile
from typing import Any

import numpy as np

from .base import TTSEngine, VoiceInfo, apply_speed, dtype_kwargs, to_mono_float32

log = logging.getLogger("voicebox.engines.tts")


def split_sentences(text: str, max_chars: int) -> list[str]:
    """Split text into chunks of whole sentences, each at most ~max_chars long."""
    text = re.sub(r"[ \t]+", " ", (text or "").strip())
    if not text:
        return []
    sentences = [s.strip() for s in re.split(r"(?<=[.!?;:。！？])\s+|\n+", text) if s.strip()]
    chunks: list[str] = []
    current = ""
    for sentence in sentences:
        # Hard-split very long sentences on commas/whitespace.
        while len(sentence) > max_chars:
            cut = max(sentence.rfind(",", 0, max_chars), sentence.rfind(" ", 0, max_chars))
            cut = cut if cut > max_chars // 3 else max_chars
            head, sentence = sentence[: cut + 1].strip(), sentence[cut + 1 :].strip()
            if current:
                chunks.append(current)
                current = ""
            chunks.append(head)
        if current and len(current) + 1 + len(sentence) > max_chars:
            chunks.append(current)
            current = sentence
        else:
            current = f"{current} {sentence}".strip()
    if current:
        chunks.append(current)
    return chunks


def _join(parts: list[np.ndarray], sample_rate: int, gap_s: float = 0.12) -> np.ndarray:
    parts = [p for p in parts if p.size]
    if not parts:
        return np.zeros(0, dtype=np.float32)
    gap = np.zeros(int(sample_rate * gap_s), dtype=np.float32)
    out: list[np.ndarray] = []
    for i, p in enumerate(parts):
        if i:
            out.append(gap)
        out.append(p)
    return np.concatenate(out).astype(np.float32, copy=False)


# =============================================================================== VITS / MMS


def _enable_vits_phonemizer() -> None:
    """Let VitsTokenizer use the bundled espeak-ng phonemizer.

    Phonemizing VITS checkpoints (e.g. kakao-enterprise/vits-ljs) need `phonemizer`.
    It is installed by kokoro/misaki as the `phonemizer-fork` distribution, which
    transformers' metadata-based check doesn't recognise, and espeak-ng comes from
    `espeakng_loader` rather than a system install.
    """
    try:
        import phonemizer
        from transformers.models.vits import tokenization_vits as tv
    except ImportError:
        return
    try:
        import espeakng_loader
        from phonemizer.backend.espeak.wrapper import EspeakWrapper

        EspeakWrapper.set_library(espeakng_loader.get_library_path())
        EspeakWrapper.set_data_path(espeakng_loader.get_data_path())
    except Exception as exc:  # noqa: BLE001 - fall back to a system espeak-ng if present
        log.info("espeakng_loader unavailable (%s); relying on system espeak-ng", exc)
    tv.phonemizer = phonemizer
    tv.is_phonemizer_available = lambda: True


class VitsEngine(TTSEngine):
    """Single-speaker VITS models (MMS covers 1100+ languages, one repo per language)."""

    max_chars = 400

    def load(self) -> None:
        import torch
        from transformers import AutoTokenizer, VitsModel

        _enable_vits_phonemizer()
        self.tokenizer = AutoTokenizer.from_pretrained(self.model_id)
        self.model = VitsModel.from_pretrained(self.model_id, **dtype_kwargs()).to(self.device).eval()
        self.sample_rate = int(self.model.config.sampling_rate)

    def synthesize(self, text, voice=None, speed=1.0, language=None):
        import torch

        chunks = split_sentences(text, self.max_chars)

        def run() -> np.ndarray:
            self.model.speaking_rate = float(min(max(speed or 1.0, 0.25), 4.0))
            parts = []
            for chunk in chunks:
                inputs = self.tokenizer(chunk, return_tensors="pt").to(self.device)
                if inputs["input_ids"].shape[-1] == 0:
                    continue  # nothing pronounceable for this tokenizer (e.g. wrong script)
                with torch.inference_mode():
                    wav = self.model(**inputs).waveform
                parts.append(to_mono_float32(wav))
            return _join(parts, self.sample_rate)

        return self._run_with_fallback(run), self.sample_rate


# =============================================================================== SpeechT5

SPEECHT5_VOCODER = "microsoft/speecht5_hifigan"
XVECTOR_REPO = "Matthijs/cmu-arctic-xvectors"
XVECTOR_FILE = "spkrec-xvect.zip"
# The canonical "speaker 7306" from the HF docs is slt / arctic_a0508.
_XVECTOR_UTTERANCE = "arctic_a0508"

# speaker key -> voice metadata
SPEECHT5_VOICES: tuple[VoiceInfo, ...] = (
    {"id": "slt", "name": "Sally", "language": "en-us", "gender": "female"},
    {"id": "clb", "name": "Clara", "language": "en-us", "gender": "female"},
    {"id": "bdl", "name": "Ben", "language": "en-us", "gender": "male"},
    {"id": "rms", "name": "Ross", "language": "en-us", "gender": "male"},
    {"id": "awb", "name": "Alan", "language": "en-gb", "gender": "male"},
    {"id": "jmk", "name": "James", "language": "en-ca", "gender": "male"},
    {"id": "ksp", "name": "Kiran", "language": "en-in", "gender": "male"},
)
SPEECHT5_DEFAULT_VOICE = "slt"

_xvector_lock = threading.Lock()
_xvector_cache: dict[str, np.ndarray] = {}


def load_xvectors(download: bool = True) -> dict[str, np.ndarray]:
    """Return {speaker_key: 512-d x-vector} from the CMU ARCTIC zip (no `datasets` dependency).

    Falls back to deterministic pseudo-embeddings if the dataset can't be fetched.
    """
    with _xvector_lock:
        if _xvector_cache:
            return dict(_xvector_cache)
        keys = [v["id"] for v in SPEECHT5_VOICES]
        try:
            from huggingface_hub import hf_hub_download

            path = hf_hub_download(
                XVECTOR_REPO, XVECTOR_FILE, repo_type="dataset", local_files_only=not download
            )
            with zipfile.ZipFile(path) as zf:
                names = [n for n in zf.namelist() if n.endswith(".npy")]
                for key in keys:
                    prefix = f"cmu_us_{key}_arctic-wav-"
                    candidates = sorted(n for n in names if n.rsplit("/", 1)[-1].startswith(prefix))
                    if not candidates:
                        continue
                    preferred = [n for n in candidates if _XVECTOR_UTTERANCE in n]
                    with zf.open((preferred or candidates)[0]) as fh:
                        vec = np.load(io.BytesIO(fh.read())).astype(np.float32).reshape(-1)
                    _xvector_cache[key] = vec
        except Exception as exc:  # noqa: BLE001 - offline or dataset moved
            log.warning("speecht5: x-vectors unavailable (%s); using deterministic fallback", exc)
        for i, key in enumerate(keys):
            if key not in _xvector_cache:
                rng = np.random.default_rng(1234 + i)
                vec = rng.standard_normal(512).astype(np.float32)
                _xvector_cache[key] = vec / np.linalg.norm(vec) * 0.9
        return dict(_xvector_cache)


class SpeechT5Engine(TTSEngine):
    sample_rate = 16000
    max_chars = 250  # SpeechT5 has a 600-token text limit; stay well below.

    def load(self) -> None:
        import torch
        from transformers import SpeechT5ForTextToSpeech, SpeechT5HifiGan, SpeechT5Processor

        self.processor = SpeechT5Processor.from_pretrained(self.model_id)
        self.model = SpeechT5ForTextToSpeech.from_pretrained(self.model_id, **dtype_kwargs())
        self.model = self.model.to(self.device).eval()
        self.vocoder = SpeechT5HifiGan.from_pretrained(SPEECHT5_VOCODER, **dtype_kwargs())
        self.vocoder = self.vocoder.to(self.device).eval()
        self.speakers = load_xvectors()

    def voices(self) -> list[VoiceInfo]:
        return [dict(v) for v in SPEECHT5_VOICES]

    def default_voice(self) -> str | None:
        return SPEECHT5_DEFAULT_VOICE

    def synthesize(self, text, voice=None, speed=1.0, language=None):
        import torch

        key = voice or SPEECHT5_DEFAULT_VOICE
        if key not in {v["id"] for v in SPEECHT5_VOICES}:
            raise ValueError(f"Unknown SpeechT5 voice '{key}'")
        chunks = split_sentences(text, self.max_chars)

        def run() -> np.ndarray:
            emb = torch.from_numpy(self.speakers[key]).unsqueeze(0).to(self.device)
            parts = []
            for chunk in chunks:
                inputs = self.processor(text=chunk, return_tensors="pt")
                ids = inputs["input_ids"][:, :590].to(self.device)
                with torch.inference_mode():
                    wav = self.model.generate_speech(ids, emb, vocoder=self.vocoder)
                parts.append(to_mono_float32(wav))
            return _join(parts, self.sample_rate)

        audio = self._run_with_fallback(run)
        return apply_speed(audio, speed), self.sample_rate


# =============================================================================== Bark

BARK_LANGUAGES: dict[str, str] = {
    "en": "English", "de": "German", "es": "Spanish", "fr": "French", "hi": "Hindi",
    "it": "Italian", "ja": "Japanese", "ko": "Korean", "pl": "Polish", "pt": "Portuguese",
    "ru": "Russian", "tr": "Turkish", "zh": "Chinese",
}
# Gender is only listed where Bark's speaker library documents it unambiguously.
_BARK_GENDER: dict[str, str] = {
    "v2/en_speaker_9": "female", "v2/de_speaker_3": "female", "v2/de_speaker_8": "female",
    "v2/es_speaker_8": "female", "v2/es_speaker_9": "female", "v2/fr_speaker_1": "female",
    "v2/fr_speaker_2": "female", "v2/zh_speaker_4": "female", "v2/zh_speaker_6": "female",
    "v2/zh_speaker_7": "female", "v2/zh_speaker_9": "female", "v2/en_speaker_6": "male",
    "v2/en_speaker_0": "male", "v2/en_speaker_1": "male", "v2/en_speaker_2": "male",
    "v2/en_speaker_3": "male", "v2/en_speaker_4": "male", "v2/en_speaker_5": "male",
    "v2/en_speaker_7": "male", "v2/en_speaker_8": "male",
}
BARK_DEFAULT_VOICE = "v2/en_speaker_6"


def bark_voices() -> list[VoiceInfo]:
    voices: list[VoiceInfo] = []
    for lang, label in BARK_LANGUAGES.items():
        for n in range(10):
            voices.append({
                "id": f"v2/{lang}_speaker_{n}",
                "name": f"{label} {n + 1}",
                "language": lang,
                "gender": _BARK_GENDER.get(f"v2/{lang}_speaker_{n}"),
            })
    voices.sort(key=lambda v: v["id"] != BARK_DEFAULT_VOICE)  # default first, otherwise stable
    return voices


class BarkEngine(TTSEngine):
    sample_rate = 24000
    max_chars = 200  # Bark generates ~13s per call; keep chunks short.

    def load(self) -> None:
        import torch
        from transformers import AutoProcessor, BarkModel

        self.processor = AutoProcessor.from_pretrained(self.model_id)
        self.model = BarkModel.from_pretrained(self.model_id, **dtype_kwargs()).to(self.device).eval()
        self.sample_rate = int(getattr(self.model.generation_config, "sample_rate", 24000))

    def voices(self) -> list[VoiceInfo]:
        return bark_voices()

    def default_voice(self) -> str | None:
        return BARK_DEFAULT_VOICE

    def synthesize(self, text, voice=None, speed=1.0, language=None):
        import torch

        preset = voice or (f"v2/{language[:2].lower()}_speaker_0" if language and language[:2].lower()
                           in BARK_LANGUAGES else BARK_DEFAULT_VOICE)
        chunks = split_sentences(text, self.max_chars)

        def run() -> np.ndarray:
            parts = []
            for chunk in chunks:
                inputs = self.processor(chunk, voice_preset=preset, return_tensors="pt")
                inputs = {k: (v.to(self.device) if hasattr(v, "to") else v) for k, v in inputs.items()}
                if "history_prompt" in inputs and inputs["history_prompt"] is not None:
                    inputs["history_prompt"] = {
                        k: v.to(self.device) for k, v in inputs["history_prompt"].items()
                    }
                with torch.inference_mode():
                    wav = self.model.generate(**inputs, pad_token_id=self.processor.tokenizer.pad_token_id)
                parts.append(to_mono_float32(wav))
            return _join(parts, self.sample_rate, gap_s=0.2)

        audio = self._run_with_fallback(run)
        return apply_speed(audio, speed), self.sample_rate


# =============================================================================== generic pipeline


class PipelineTTSEngine(TTSEngine):
    """Best-effort `pipeline("text-to-speech")` for other transformers TTS repos."""

    max_chars = 300

    def load(self) -> None:
        import torch
        from transformers import pipeline

        self.pipe = pipeline("text-to-speech", model=self.model_id, device=self.device, **dtype_kwargs())
        self.sample_rate = 0

    def synthesize(self, text, voice=None, speed=1.0, language=None):
        chunks = split_sentences(text, self.max_chars)

        def run() -> tuple[np.ndarray, int]:
            parts, sr = [], 16000
            for chunk in chunks:
                out = self.pipe(chunk)
                if isinstance(out, list):
                    out = out[0]
                sr = int(out.get("sampling_rate") or sr)
                parts.append(to_mono_float32(out["audio"]))
            return _join(parts, sr), sr

        audio, sr = self._run_with_fallback(run)
        self.sample_rate = sr
        return apply_speed(audio, speed), sr
