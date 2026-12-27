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

from .. import params as P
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


_SENTENCE_END = re.compile(r"(?<=[.!?;:。！？])\s+|\n+")


def sentences(text: str, max_chars: int) -> list[str]:
    """One chunk per sentence (long sentences still split at ~max_chars)."""
    out: list[str] = []
    for sentence in _SENTENCE_END.split((text or "").strip()):
        out.extend(split_sentences(sentence, max_chars))
    return out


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
        # VitsModel copies these from its config in __init__ and reads them on every forward.
        cfg = self.model.config
        self._noise_defaults = (float(cfg.noise_scale), float(cfg.noise_scale_duration))
        # MMS tokenizers drop punctuation (normalize=True, no phonemizer), so the model can't
        # hear sentence ends: generate sentence by sentence and put the pause in between.
        tok = self.tokenizer
        self._per_sentence = bool(getattr(tok, "normalize", False)) and not getattr(tok, "phonemize", False)

    def synthesize(self, text, voice=None, speed=1.0, language=None, params=None):
        import torch

        params = params or {}
        chunks = (sentences if getattr(self, "_per_sentence", False) else split_sentences)(text, self.max_chars)
        noise, noise_duration = getattr(self, "_noise_defaults", (0.667, 0.8))

        def run() -> np.ndarray:
            self.model.speaking_rate = float(min(max(speed or 1.0, 0.25), 4.0))
            self.model.noise_scale = float(params.get("noise_scale", noise))
            self.model.noise_scale_duration = float(params.get("noise_scale_duration", noise_duration))
            parts = []
            for chunk in chunks:
                inputs = self.tokenizer(chunk, return_tensors="pt").to(self.device)
                if inputs["input_ids"].shape[-1] == 0:
                    continue  # nothing pronounceable for this tokenizer (e.g. wrong script)
                with torch.inference_mode():
                    wav = self.model(**inputs).waveform
                parts.append(to_mono_float32(wav))
            return _join(parts, self.sample_rate)

        def seeded_run() -> np.ndarray:
            with P.seeded(params.get("seed")):
                return run()

        return self._run_with_fallback(seeded_run), self.sample_rate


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

    def synthesize(self, text, voice=None, speed=1.0, language=None, params=None):
        import torch

        params = params or {}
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

        def seeded_run() -> np.ndarray:
            # The decoder prenet applies dropout even in eval mode, so takes vary.
            with P.seeded(params.get("seed")):
                return run()

        audio = self._run_with_fallback(seeded_run)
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


# Bark's tokenizer (bert-base-multilingual-cased) has no "…", "—", "–" or curly quotes: they
# become [UNK]. Map them to the ASCII forms it knows ("...", "-", "'", '"').
_BARK_PUNCT = str.maketrans({"…": "...", "—": " - ", "–": " - ", "‘": "'", "’": "'", "“": '"', "”": '"'})


def bark_normalize_text(text: str) -> str:
    return re.sub(r"[ \t]{2,}", " ", (text or "").translate(_BARK_PUNCT))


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

    def synthesize(self, text, voice=None, speed=1.0, language=None, params=None):
        import torch

        params = params or {}
        text = bark_normalize_text(text)
        # BarkModel.generate routes `semantic_*` / `coarse_*` / `fine_*` kwargs to the sub-models.
        gen: dict[str, Any] = {}
        if "text_temperature" in params:
            gen["semantic_temperature"] = float(params["text_temperature"])
        if "waveform_temperature" in params:
            gen["coarse_temperature"] = float(params["waveform_temperature"])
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
                    wav = self.model.generate(**inputs, **gen, pad_token_id=self.processor.tokenizer.pad_token_id)
                parts.append(to_mono_float32(wav))
            return _join(parts, self.sample_rate, gap_s=0.2)

        def seeded_run() -> np.ndarray:
            with P.seeded(params.get("seed")):
                return run()

        audio = self._run_with_fallback(seeded_run)
        return apply_speed(audio, speed), self.sample_rate


# =============================================================================== generic pipeline


MUSICGEN_FRAME_RATE = 50  # EnCodec 32 kHz: 50 token frames per second


class PipelineTTSEngine(TTSEngine):
    """Best-effort `pipeline("text-to-speech")` for other transformers TTS repos."""

    max_chars = 300

    def load(self) -> None:
        import torch
        from transformers import pipeline

        self.pipe = pipeline("text-to-speech", model=self.model_id, device=self.device, **dtype_kwargs())
        self.sample_rate = 0
        cfg = getattr(self.pipe.model, "config", None)
        self._musicgen = str(getattr(cfg, "model_type", "")).startswith("musicgen")
        encoder = getattr(cfg, "audio_encoder", None)
        self._frame_rate = int(getattr(encoder, "frame_rate", 0) or MUSICGEN_FRAME_RATE)

    def _generate_kwargs(self, params: dict[str, Any]) -> dict[str, Any]:
        if not getattr(self, "_musicgen", False):
            return {}
        gen: dict[str, Any] = {}
        if "duration" in params:
            gen["max_new_tokens"] = max(1, int(round(float(params["duration"]) * self._frame_rate)))
        if "guidance_scale" in params:
            gen["guidance_scale"] = float(params["guidance_scale"])
        if "temperature" in params:
            gen["temperature"] = float(params["temperature"])
        return gen

    def synthesize(self, text, voice=None, speed=1.0, language=None, params=None):
        params = params or {}
        chunks = split_sentences(text, self.max_chars)
        gen = self._generate_kwargs(params)

        def run() -> tuple[np.ndarray, int]:
            parts, sr = [], 16000
            for chunk in chunks:
                out = self.pipe(chunk, generate_kwargs=dict(gen)) if gen else self.pipe(chunk)
                if isinstance(out, list):
                    out = out[0]
                sr = int(out.get("sampling_rate") or sr)
                parts.append(to_mono_float32(out["audio"]))
            return _join(parts, sr), sr

        def seeded_run() -> tuple[np.ndarray, int]:
            with P.seeded(params.get("seed")):
                return run()

        audio, sr = self._run_with_fallback(seeded_run)
        self.sample_rate = sr
        return apply_speed(audio, speed), sr


# =============================================================================== capabilities
#
# Verified against transformers 4.57:
# - VitsModel.__init__ copies config.speaking_rate / noise_scale / noise_scale_duration onto
#   the model; forward() uses length_scale = 1 / speaking_rate, `noise_scale_duration` for the
#   stochastic duration predictor and `noise_scale` for the prior latents (torch.randn).
#   VitsTokenizer with normalize=True and no phonemizer (MMS) strips every character outside
#   its vocab (digits, punctuation); phonemizing checkpoints (vits-ljs) run espeak with
#   preserve_punctuation=True, which also reads digits as words.
# - SpeechT5SpeechDecoderPrenet._consistent_dropout runs torch.bernoulli even in eval mode,
#   so generate_speech is stochastic. It has no speed control (we time-stretch).
# - BarkModel.generate strips `semantic_` / `coarse_` / `fine_` prefixes and passes the rest to
#   each sub-model; semantic and coarse sample (do_sample=True, temperature 0.7 in the suno
#   generation configs), fine always samples at its own 0.5. Its BERT tokenizer keeps CAPS
#   (do_lower_case=false) and has "♪" and "[" "]" but no "…", "—" or curly quotes.
# - MusicgenForConditionalGeneration.generate deep-copies the generation config and applies
#   max_new_tokens (50 frames per second of audio), guidance_scale (> 1 enables
#   classifier-free guidance) and temperature (do_sample=True by default).

_VITS_DEFAULTS = (0.667, 0.8)  # VitsConfig defaults for noise_scale, noise_scale_duration
_BARK_TEMPERATURE = 0.7


def _vits_flavour(model_id: str) -> dict[str, Any]:
    """{'mms': bool, 'uroman': bool, 'noise': float, 'noise_duration': float} from cached files."""
    tok = P.snapshot_json(model_id, "tokenizer_config.json") or {}
    cfg = P.snapshot_json(model_id, "config.json") or {}
    if tok:
        mms = bool(tok.get("normalize")) and not tok.get("phonemize")
        uroman = bool(tok.get("is_uroman"))
    else:  # not downloaded: MMS repos are named facebook/mms-tts-<iso639-3>
        mms = "mms-tts" in model_id.lower()
        uroman = False
    return {
        "mms": mms,
        "uroman": uroman,
        "noise": float(cfg.get("noise_scale", _VITS_DEFAULTS[0])),
        "noise_duration": float(cfg.get("noise_scale_duration", _VITS_DEFAULTS[1])),
    }


def _is_english(model: dict[str, Any]) -> bool:
    model_id = (model.get("id") or "").lower()
    m = re.search(r"mms-tts-([a-z]{3})\b", model_id)
    if m:
        return m.group(1) == "eng"
    langs = [str(x).lower() for x in model.get("languages") or []]
    return not langs or any(x.startswith("en") or x == "eng" for x in langs)


_PLAIN_SAMPLES = [
    P.sample("welcome", "Welcome", "hand.wave",
             "Hello! Welcome to VoiceBox. Ready to bring your words to life?\n\n"
             "Take a breath and listen. Where shall we go next? Somewhere wonderful!\n\n"
             "The train leaves at seven forty-five from platform twelve. Try another voice, or change the speed."),
    P.sample("pauses", "Pauses", "ellipsis", "First, take a breath. Then let it go. Slowly."),
    P.sample("question", "Questions", "questionmark.bubble",
             "Are you coming with us? Or would you rather stay here?"),
    P.sample("excitement", "Excitement", "exclamationmark.bubble", "This is amazing! Absolutely amazing!"),
    P.sample("numbers", "Spelled-out numbers", "number",
             "The train leaves at seven forty-five from platform twelve, and a ticket costs nineteen dollars."),
    P.sample("abbreviations", "Abbreviations", "textformat.abc",
             "Doctor Patel lives at forty-two Baker Street, apartment three B."),
    P.sample("narration", "Narration", "book",
             "Once upon a time, in a quiet village by the sea, there lived an old lighthouse keeper "
             "who knew every star by name."),
]


def vits_capabilities(model: dict[str, Any], voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    f = _vits_flavour(model.get("id") or "")
    english = _is_english(model)
    parameters = [
        P.speed(help="Speaking rate. VITS changes the timing natively."),
        P.number("noise_scale", "Expressiveness", min=0.0, max=1.5, step=0.05, default=round(f["noise"], 3),
                 help="How much the intonation varies. Higher sounds livelier but less stable; 0 is flat."),
        P.number("noise_scale_duration", "Rhythm variation", min=0.0, max=1.5, step=0.05,
                 default=round(f["noise_duration"], 3),
                 help="How much the length of each sound varies. 0 gives the same timing every time."),
        P.seed(),
    ]
    samples = list(_PLAIN_SAMPLES) if english else []
    return {"parameters": parameters, "samples": samples}


def speecht5_capabilities(model: dict[str, Any], voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    parameters = [
        P.speed(help="Applied after generation by time-stretching, so the pitch stays the same."),
        P.seed(help="SpeechT5 adds a little randomness to every take. Fix the seed to repeat one exactly. "
                    "Leave empty for random."),
    ]
    return {"parameters": parameters, "samples": list(_PLAIN_SAMPLES)}


_BARK_CUES = ("[laughter]", "[laughs]", "[sighs]", "[music]", "[gasps]", "[clears throat]")


def bark_capabilities(model: dict[str, Any], voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    gen = P.snapshot_json(model.get("id") or "", "generation_config.json") or {}
    text_t = float((gen.get("semantic_config") or {}).get("temperature") or _BARK_TEMPERATURE)
    wave_t = float((gen.get("coarse_acoustics_config") or {}).get("temperature") or _BARK_TEMPERATURE)
    parameters = [
        P.speed(help="Applied after generation by time-stretching, so the pitch stays the same."),
        P.number("text_temperature", "Text temperature", min=0.1, max=1.5, step=0.05, default=round(text_t, 3),
                 help="Randomness of what is said and how. Higher is more expressive and surprising; "
                      "lower follows the text more closely."),
        P.number("waveform_temperature", "Waveform temperature", min=0.1, max=1.5, step=0.05,
                 default=round(wave_t, 3),
                 help="Randomness of the sound itself. Lower is cleaner, higher is livelier but can add artifacts."),
        P.seed(help="Bark is generative and every take differs. Fix the seed to repeat a take. "
                    "Leave empty for random."),
    ]
    samples = [
        P.sample("welcome", "Welcome", "hand.wave",
                 "[clears throat] Hello! Welcome to VoiceBox.\n\n"
                 "Wait... we made it? [gasps] We really made it! [laughs]\n\n"
                 "[sighs] What a day. And, uh — what should we try NEXT?\n\n"
                 "♪ A little tune to end the day ♪"),
        P.sample("laughter", "Laughter", "face.smiling",
                 "And then he walked straight into the glass door. [laughs] I still can't believe it."),
        P.sample("sigh", "Sigh", "wind", "[sighs] Another Monday. Okay, coffee first, then everything else."),
        P.sample("surprise", "Surprise", "exclamationmark.bubble", "[gasps] Is that really you? It's been years!"),
        P.sample("hesitation", "Hesitation", "ellipsis",
                 "So, uh... I was thinking — maybe — we could, um, try again tomorrow?"),
        P.sample("emphasis", "Emphasis", "textformat.size.larger", "No, no. I said the BLUE one, not the red one."),
        P.sample("singing", "Singing", "music.note", "♪ Oh, the morning sun is rising and the coffee's on the stove ♪"),
    ]
    return {"parameters": parameters, "samples": samples}


def _is_musicgen(model: dict[str, Any]) -> bool:
    model_id = model.get("id") or ""
    if "musicgen" in model_id.lower():
        return True
    cfg = P.snapshot_json(model_id, "config.json") or {}
    return str(cfg.get("model_type", "")).startswith("musicgen")


def pipeline_capabilities(model: dict[str, Any], voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    if not _is_musicgen(model):
        return {
            "parameters": [P.speed(help="Applied after generation by time-stretching, so the pitch stays the same.")],
            "samples": [_PLAIN_SAMPLES[0]],
        }
    gen = P.snapshot_json(model.get("id") or "", "generation_config.json") or {}
    max_tokens = int(gen.get("max_new_tokens") or 1500)
    duration = int(min(30, max(1, round(max_tokens / MUSICGEN_FRAME_RATE))))
    guidance = float(gen.get("guidance_scale") or 3.0)
    temperature = float(gen.get("temperature") or 1.0)
    parameters = [
        P.number("duration", "Duration", kind="int", min=1, max=30, step=1, default=duration, group="basic",
                 unit="s", help="Length of each clip. Shorter clips generate much faster."),
        P.number("guidance_scale", "Prompt guidance", min=1.0, max=10.0, step=0.5, default=guidance,
                 help="How closely the music follows the description. Higher is more literal; "
                      "1 turns guidance off and generates faster."),
        P.number("temperature", "Temperature", min=0.1, max=2.0, step=0.05, default=temperature,
                 help="Randomness of the music. Lower is more predictable, higher more adventurous."),
        P.seed(help="Every run is different. Fix the seed to get the same clip again. Leave empty for random."),
    ]
    samples = [
        P.sample("welcome", "Lo-fi rain", "cloud.rain",
                 "Calm lo-fi beat with soft piano chords, warm bass and gentle rain in the background, 75 BPM"),
        P.sample("lofi", "Lo-fi", "headphones",
                 "Lo-fi hip hop beat with mellow piano, soft vinyl crackle and a relaxed groove, 80 BPM"),
        P.sample("cinematic", "Cinematic", "film",
                 "Epic orchestral score with booming drums, soaring strings and brass, building to a heroic climax"),
        P.sample("synthpop", "Synth-pop", "pianokeys",
                 "Upbeat 80s synth-pop with punchy drums, bright arpeggiated synths and a catchy bassline, 120 BPM"),
        P.sample("acoustic", "Acoustic", "guitars",
                 "Warm acoustic folk guitar with gentle fingerpicking and light percussion, calm and hopeful"),
        P.sample("ambient", "Ambient", "cloud",
                 "Dreamy ambient pads with slow evolving textures and distant chimes, peaceful and spacious"),
    ]
    return {"parameters": parameters, "samples": samples}
