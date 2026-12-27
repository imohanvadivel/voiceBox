"""Capability descriptors: schema shape, sample validity, validation, and params reaching
the engines. No network and no model weights: engines get fake models/pipelines."""

from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))

from voicebox_backend import engines, params, registry  # noqa: E402
from voicebox_backend.engines import kokoro_engine, transformers_tts, whisper_engine  # noqa: E402

MUSICGEN = {"id": "facebook/musicgen-small", "engine": "transformers-tts", "task": "tts", "name": "MusicGen Small"}
WAV2VEC = {"id": "facebook/wav2vec2-base-960h", "engine": "transformers-asr", "task": "stt", "name": "wav2vec2"}
LINK = re.compile(r"\[([^\]]+)\]\(([^\)]*)\)")


@pytest.fixture(autouse=True)
def _isolated_cache(tmp_path, monkeypatch):
    monkeypatch.setenv("VOICEBOX_APP_SUPPORT", str(tmp_path / "support"))
    monkeypatch.setenv("HF_HOME", str(tmp_path / "support" / "hf-cache"))
    monkeypatch.delenv("HF_HUB_CACHE", raising=False)
    monkeypatch.setenv("VOICEBOX_DEVICE", "cpu")
    from voicebox_backend import config

    config.device.cache_clear()
    yield
    config.device.cache_clear()


def _kokoro_voices() -> list[str]:
    """One voice per Kokoro language."""
    seen: dict[str, str] = {}
    for v in kokoro_engine.KNOWN_VOICES:
        seen.setdefault(v[0], v)
    return list(seen.values())


def _cases() -> list[tuple[dict, str | None]]:
    cases: list[tuple[dict, str | None]] = []
    for model in registry.curated_models():
        if model["engine"] == "kokoro":
            cases += [(model, v) for v in _kokoro_voices()]
        else:
            cases.append((model, None))
    return cases + [(MUSICGEN, None), (WAV2VEC, None)]


# --------------------------------------------------------------------------- schema shape

TYPES = {"float", "int", "bool", "enum", "string"}


@pytest.mark.parametrize("model,voice", _cases(), ids=lambda x: x if isinstance(x, str) else x.get("id") if isinstance(x, dict) else "-")
def test_capabilities_are_well_formed(model, voice):
    caps = engines.capabilities(model, voice=voice)
    assert caps["engine"] == model["engine"] and caps["task"] == model["task"]
    assert set(caps) == {"model_id", "engine", "task", "parameters", "samples"}
    for p in caps["parameters"]:
        assert p["type"] in TYPES and p["group"] in ("basic", "advanced") and p["label"]
        if p["type"] in ("float", "int"):
            assert p["min"] < p["max"]
            if p["default"] is None:
                assert p.get("nullable")
            else:
                assert p["min"] <= p["default"] <= p["max"]
        if p["type"] == "enum":
            assert p["default"] in [o["value"] for o in p["options"]]
        # The default always validates.
        if p["default"] is not None:
            assert params.validate({p["id"]: p["default"]}, caps["parameters"], "m") == {p["id"]: p["default"]}
    json.dumps(caps)  # serializable

    if model["task"] == "tts":
        assert caps["samples"], "every TTS engine ships samples"
    ids = [s["id"] for s in caps["samples"]]
    assert len(ids) == len(set(ids))
    for s in caps["samples"]:
        assert s["title"].strip() and s["symbol"].strip() and s["text"].strip()


def test_speech_engines_keep_speed_basic_and_musicgen_has_none():
    for model, voice in _cases():
        ids = {p["id"]: p for p in engines.capabilities(model, voice=voice)["parameters"]}
        if model["task"] == "tts" and model is not MUSICGEN:
            assert ids["speed"]["group"] == "basic" and ids["speed"]["min"] == 0.5 and ids["speed"]["max"] == 2.0
    assert "speed" not in {p["id"] for p in engines.capabilities(MUSICGEN)["parameters"]}


# --------------------------------------------------------------------------- markup in samples


def _english_kokoro():
    model = registry.get_model("hexgrad/Kokoro-82M", allow_network=False)
    return [(v, engines.capabilities(model, voice=v)) for v in ("af_heart", "bf_emma")]


def test_only_kokoro_english_samples_use_link_markup():
    for model, voice in _cases():
        caps = engines.capabilities(model, voice=voice)
        english_kokoro = model["engine"] == "kokoro" and voice[0] in "ab"
        for s in caps["samples"]:
            if not english_kokoro:
                assert not LINK.search(s["text"]), (model["id"], voice, s["id"])


def test_kokoro_markup_uses_valid_misaki_features():
    en = pytest.importorskip("misaki.en")
    for voice, caps in _english_kokoro():
        vocab = en.GB_VOCAB if voice.startswith("b") else en.US_VOCAB
        texts = [s["text"] for s in caps["samples"]]
        found = 0
        for text in texts:
            for word, feature in LINK.findall(text):
                found += 1
                if feature.startswith("/"):
                    assert feature.endswith("/") and len(feature) > 2
                    assert set(feature.strip("/")) <= vocab, (voice, word, set(feature.strip("/")) - vocab)
                else:
                    assert feature in {"+1", "+2", "-1", "-2"}, feature
        assert found >= 5


def test_kokoro_samples_parse_with_misaki_without_fallback():
    en = pytest.importorskip("misaki.en")
    spacy = pytest.importorskip("spacy")
    if not spacy.util.is_package("en_core_web_sm"):
        pytest.skip("spaCy en_core_web_sm is not installed")
    for voice, caps in _english_kokoro():
        g2p = en.G2P(trf=False, british=voice.startswith("b"), fallback=None, unk="❓")
        for s in caps["samples"]:
            # server.chunk_text joins line breaks with spaces before the engine sees the text.
            phonemes, _ = g2p(" ".join(s["text"].split()))
            assert "❓" not in phonemes, (voice, s["id"], phonemes)
            for _, feature in LINK.findall(s["text"]):
                if feature.startswith("/"):
                    assert feature.strip("/") in phonemes, (voice, feature, phonemes)


def test_bark_samples_only_use_known_cues_and_tokens():
    caps = engines.capabilities(registry.get_model("suno/bark-small", allow_network=False))
    for s in caps["samples"]:
        for cue in re.findall(r"\[[^\]]*\]", s["text"]):
            assert cue in transformers_tts._BARK_CUES, cue
        normalized = transformers_tts.bark_normalize_text(s["text"])
        assert not set(normalized) & set("…—–‘’“”"), s["id"]


def test_bark_normalizes_punctuation_its_tokenizer_lacks():
    assert transformers_tts.bark_normalize_text("Wait… it’s “me” — again") == "Wait... it's \"me\" - again"


def test_mms_non_english_has_no_english_samples():
    caps = engines.capabilities({"id": "facebook/mms-tts-fra", "engine": "vits", "task": "tts", "languages": ["fr"]})
    assert caps["samples"] == []


# --------------------------------------------------------------------------- validation


SCHEMA = [
    params.speed(),
    params.number("noise_scale", "Expressiveness", min=0.0, max=1.5, default=0.667),
    params.seed(),
    params.enum("timestamps", "Timestamps", [("none", "Off"), ("word", "Words")], "none"),
    params.string("initial_prompt", "Vocabulary hint", max_length=10),
    {"id": "flag", "label": "Flag", "type": "bool", "default": False, "group": "advanced"},
]


def test_validate_coerces_types():
    clean = params.validate({"speed": "1.5", "noise_scale": 1, "seed": 42.0, "timestamps": "WORD",
                             "initial_prompt": "  hi  ", "flag": "true"}, SCHEMA, "M")
    assert clean == {"speed": 1.5, "noise_scale": 1.0, "seed": 42, "timestamps": "word",
                     "initial_prompt": "hi", "flag": True}
    assert isinstance(clean["seed"], int) and isinstance(clean["noise_scale"], float)
    assert params.validate({"seed": None, "initial_prompt": "   "}, SCHEMA, "M") == {}
    assert params.validate(None, SCHEMA, "M") == {}


@pytest.mark.parametrize("bad,message", [
    ({"nope": 1}, "Unknown setting 'nope' for M."),
    ({"speed": 3}, "Speed must be between 0.5 and 2."),
    ({"speed": True}, "Speed must be a number."),
    ({"speed": float("nan")}, "Speed must be a number."),
    ({"seed": -1}, "Seed must be between 0 and 2147483647."),
    ({"seed": "4.2"}, "Seed must be a whole number."),
    ({"timestamps": "chars"}, "Timestamps must be one of 'none', 'word'."),
    ({"initial_prompt": 5}, "Vocabulary hint must be text."),
    ({"initial_prompt": "x" * 11}, "Vocabulary hint is too long (max 10 characters)."),
    ({"flag": "maybe"}, "Flag must be on or off."),
    ([1], "Settings must be a JSON object."),
])
def test_validate_rejects_in_plain_language(bad, message):
    with pytest.raises(params.ParamError) as exc:
        params.validate(bad, SCHEMA, "M")
    assert str(exc.value) == message


def test_parse_json_object():
    assert params.parse_json_object(None) is None and params.parse_json_object(" ") is None
    assert params.parse_json_object('{"a": 1}') == {"a": 1}
    for raw in ("[1]", '"x"', "{oops"):
        with pytest.raises(params.ParamError):
            params.parse_json_object(raw)


# --------------------------------------------------------------------------- stays cheap


def test_capabilities_never_import_torch(tmp_path):
    code = (
        "import sys; sys.path.insert(0, %r)\n"
        "from voicebox_backend import engines, registry\n"
        "for m in registry.curated_models():\n"
        "    engines.capabilities(m); engines.validate_params(m, {})\n"
        "engines.capabilities({'id': 'facebook/musicgen-small', 'engine': 'transformers-tts', 'task': 'tts'})\n"
        "engines.validate_params(registry.get_model('openai/whisper-small', allow_network=False), {'num_beams': 2})\n"
        "from fastapi.testclient import TestClient\n"
        "from voicebox_backend.server import app\n"
        "with TestClient(app) as c:\n"
        "    for m in registry.curated_models():\n"
        "        assert c.get('/models/' + m['id'] + '/capabilities').status_code == 200\n"
        "assert 'torch' not in sys.modules and 'transformers' not in sys.modules, 'heavy import'\n"
    ) % str(BACKEND)
    env = {"VOICEBOX_APP_SUPPORT": str(tmp_path / "isolated"), "HF_HUB_OFFLINE": "1", "PATH": "/usr/bin:/bin"}
    subprocess.run([sys.executable, "-c", code], check=True, env=env, timeout=120)


# --------------------------------------------------------------------------- params reach engines

try:
    import torch
except ImportError:  # pragma: no cover - the app venv always has torch
    torch = None
needs_torch = pytest.mark.skipif(torch is None, reason="torch is not installed")


@needs_torch
def test_seeded_is_reproducible_and_rerandomises():
    with params.seeded(123):
        a = torch.randn(8)
    with params.seeded(123):
        b = torch.randn(8)
    assert torch.equal(a, b)
    assert not torch.equal(torch.randn(8), a)  # generator was re-seeded from entropy
    with params.seeded(None):
        torch.randn(1)


class _Inputs(dict):
    def to(self, _device):
        return self


@needs_torch
def test_vits_applies_noise_settings_and_seed():
    seen = []

    class Model:
        speaking_rate = noise_scale = noise_scale_duration = None

        def __call__(self, **inputs):
            seen.append((self.speaking_rate, self.noise_scale, self.noise_scale_duration, float(torch.rand(1))))
            return type("Out", (), {"waveform": np.full(4000, 0.1, dtype=np.float32)})()

    engine = transformers_tts.VitsEngine({"id": "facebook/mms-tts-eng", "engine": "vits"})
    engine.model, engine.sample_rate = Model(), 16000
    engine.tokenizer = lambda text, return_tensors=None: _Inputs(input_ids=torch.ones(1, len(text)))
    engine._noise_defaults, engine._per_sentence = (0.667, 0.8), True

    engine.synthesize("One. Two!", speed=1.25, params={"noise_scale": 0.3, "seed": 5})
    assert [s[:3] for s in seen] == [(1.25, 0.3, 0.8)] * 2  # MMS: one forward per sentence
    first = [s[3] for s in seen]
    seen.clear()
    engine.synthesize("One. Two!", speed=1.25, params={"noise_scale": 0.3, "seed": 5})
    assert [s[3] for s in seen] == first  # same seed, same randomness
    seen.clear()
    engine.synthesize("One.")
    assert seen[0][:3] == (1.0, 0.667, 0.8)  # unset params fall back to the model's config


@needs_torch
def test_bark_routes_temperatures_to_sub_models():
    calls = []

    class Processor:
        tokenizer = type("Tok", (), {"pad_token_id": 0})()

        def __call__(self, text, voice_preset=None, return_tensors=None):
            calls.append(("text", text))
            return {"input_ids": torch.ones(1, 3, dtype=torch.long)}

    class Model:
        def generate(self, **kwargs):
            calls.append(("gen", {k: v for k, v in kwargs.items() if k != "input_ids"}))
            return torch.full((1, 2400), 0.1)

    engine = transformers_tts.BarkEngine({"id": "suno/bark-small", "engine": "bark"})
    engine.processor, engine.model, engine.sample_rate = Processor(), Model(), 24000
    engine.synthesize("Hi… there", params={"text_temperature": 0.5, "waveform_temperature": 0.9, "seed": 1})
    assert calls[0] == ("text", "Hi... there")
    assert calls[1][1] == {"semantic_temperature": 0.5, "coarse_temperature": 0.9, "pad_token_id": 0}


@needs_torch
def test_musicgen_maps_duration_to_tokens():
    calls = []

    def pipe(text, generate_kwargs=None):
        calls.append(generate_kwargs)
        return {"audio": np.full(3200, 0.1, dtype=np.float32), "sampling_rate": 32000}

    engine = transformers_tts.PipelineTTSEngine(MUSICGEN)
    engine.pipe, engine._musicgen, engine._frame_rate = pipe, True, 50
    engine.synthesize("Calm piano", params={"duration": 8, "guidance_scale": 4.5, "temperature": 0.8, "seed": 3})
    assert calls == [{"max_new_tokens": 400, "guidance_scale": 4.5, "temperature": 0.8}]
    calls.clear()
    engine.synthesize("Calm piano")
    assert calls == [None]  # no params: the model's own generation config


@needs_torch
def test_whisper_passes_beams_temperature_prompt_and_word_timestamps():
    calls = []

    class Processor:
        def get_prompt_ids(self, text, return_tensors=None):
            calls.append(("prompt", text))
            return torch.arange(300)  # longer than Whisper allows: gets trimmed

    def pipe(inputs, **kwargs):
        calls.append(("pipe", kwargs))
        return {"text": " hi there ", "chunks": [{"text": " hi", "timestamp": (0.0, 0.4)},
                                                  {"text": " there", "timestamp": (0.4, 0.9)}]}

    engine = whisper_engine.WhisperEngine({"id": "openai/whisper-tiny", "engine": "whisper"})
    engine.processor, engine.pipe = Processor(), pipe
    engine.model = type("M", (), {"generation_config": type("G", (), {"alignment_heads": [[1, 0]]})()})()
    engine._multilingual, engine._id_to_lang = False, {}
    out = engine.transcribe(np.zeros(16000, dtype=np.float32), 16000, timestamps=False,
                            params={"timestamps": "word", "num_beams": 3, "temperature": 0.4,
                                    "initial_prompt": "Kokoro"})
    kwargs = calls[-1][1]
    assert calls[0] == ("prompt", "Kokoro")
    assert kwargs["return_timestamps"] == "word"
    assert kwargs["generate_kwargs"]["num_beams"] == 3 and kwargs["generate_kwargs"]["temperature"] == 0.4
    prompt = kwargs["generate_kwargs"]["prompt_ids"]
    assert prompt.shape[-1] == whisper_engine._MAX_PROMPT_TOKENS + 1 and int(prompt[0]) == 0
    assert out["segments"] == [{"start": 0.0, "end": 0.4, "text": "hi"}, {"start": 0.4, "end": 0.9, "text": "there"}]

    # An explicit beam size of 1 must reach generate, overriding a beam-search default.
    engine.transcribe(np.zeros(16000, dtype=np.float32), 16000, timestamps=False, params={"num_beams": 1})
    assert calls[-1][1]["generate_kwargs"]["num_beams"] == 1

    # No alignment heads: word timings fall back to segments.
    engine.model.generation_config.alignment_heads = None
    engine.transcribe(np.zeros(16000, dtype=np.float32), 16000, params={"timestamps": "word"})
    assert calls[-1][1]["return_timestamps"] is True and calls[-1][1]["generate_kwargs"] == {}


@needs_torch
def test_ctc_word_and_segment_modes():
    words = [{"text": "hi", "timestamp": (0.0, 0.3)}, {"text": "there", "timestamp": (0.35, 0.7)}]
    engine = whisper_engine.PipelineASREngine(WAV2VEC)
    engine.pipe = lambda inputs, **kw: {"text": "hi there", "chunks": words if kw.get("return_timestamps") else None}
    audio = np.zeros(16000, dtype=np.float32)
    assert len(engine.transcribe(audio, 16000, params={"timestamps": "word"})["segments"]) == 2
    assert engine.transcribe(audio, 16000, params={"timestamps": "segment"})["segments"] == [
        {"start": 0.0, "end": 0.7, "text": "hi there"}]
    assert engine.transcribe(audio, 16000, timestamps=True)["segments"][0]["text"] == "hi there"
    assert engine.transcribe(audio, 16000, params={"timestamps": "none"})["segments"] == []
