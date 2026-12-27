"""Kokoro-82M engine (hexgrad/Kokoro-82M) via the `kokoro` package.

One `KModel` is shared by lazily-created per-language `KPipeline`s. Voice ids
encode language and gender: `af_heart` -> American English, female, "Heart".
"""

from __future__ import annotations

import logging
import re
from pathlib import Path
from typing import Any

import numpy as np

from .. import params as P
from .base import TTSEngine, VoiceInfo, apply_speed, to_mono_float32

log = logging.getLogger("voicebox.engines.kokoro")

DEFAULT_REPO = "hexgrad/Kokoro-82M"
DEFAULT_VOICE = "af_heart"
SAMPLE_RATE = 24000

# Language prefix -> (BCP-47-ish language tag, human label)
LANGUAGES: dict[str, tuple[str, str]] = {
    "a": ("en-us", "American English"),
    "b": ("en-gb", "British English"),
    "e": ("es", "Spanish"),
    "f": ("fr-fr", "French"),
    "h": ("hi", "Hindi"),
    "i": ("it", "Italian"),
    "j": ("ja", "Japanese"),
    "p": ("pt-br", "Brazilian Portuguese"),
    "z": ("zh", "Mandarin Chinese"),
}
_LANGUAGE_ALIASES = {tag: code for code, (tag, _) in LANGUAGES.items()} | {
    "en": "a", "english": "a", "en-uk": "b", "fr": "f", "pt": "p", "zh-cn": "z", "cmn": "z",
}

# Voices shipped in hexgrad/Kokoro-82M/voices (v1.0). Used when the repo listing isn't cached.
KNOWN_VOICES: tuple[str, ...] = (
    "af_heart", "af_alloy", "af_aoede", "af_bella", "af_jessica", "af_kore", "af_nicole",
    "af_nova", "af_river", "af_sarah", "af_sky",
    "am_adam", "am_echo", "am_eric", "am_fenrir", "am_liam", "am_michael", "am_onyx",
    "am_puck", "am_santa",
    "bf_alice", "bf_emma", "bf_isabella", "bf_lily",
    "bm_daniel", "bm_fable", "bm_george", "bm_lewis",
    "ef_dora", "em_alex", "em_santa",
    "ff_siwis",
    "hf_alpha", "hf_beta", "hm_omega", "hm_psi",
    "if_sara", "im_nicola",
    "jf_alpha", "jf_gongitsune", "jf_nezumi", "jf_tebukuro", "jm_kumo",
    "pf_dora", "pm_alex", "pm_santa",
    "zf_xiaobei", "zf_xiaoni", "zf_xiaoxiao", "zf_xiaoyi",
    "zm_yunjian", "zm_yunxi", "zm_yunxia", "zm_yunyang",
)

_VOICE_RE = re.compile(r"^([a-z])([fm])_([a-z0-9]+)$")


def voice_info(voice_id: str) -> VoiceInfo:
    """Parse `af_heart` -> {"id","name":"Heart","language":"en-us","gender":"female"}."""
    m = _VOICE_RE.match(voice_id)
    if not m:
        return {"id": voice_id, "name": voice_id, "language": None, "gender": None}
    lang, gender, name = m.groups()
    return {
        "id": voice_id,
        "name": name.replace("_", " ").title(),
        "language": LANGUAGES.get(lang, (None, None))[0],
        "gender": "female" if gender == "f" else "male",
    }


def _cached_voice_ids(repo_id: str) -> set[str]:
    """Voice ids present in any local snapshot of the repo (no network)."""
    try:
        from huggingface_hub import scan_cache_dir  # noqa: F401 - availability check
        from huggingface_hub.constants import HF_HUB_CACHE

        folder = Path(HF_HUB_CACHE) / ("models--" + repo_id.replace("/", "--")) / "snapshots"
        if not folder.is_dir():
            return set()
        return {p.stem for p in folder.glob("*/voices/*.pt")}
    except Exception:  # noqa: BLE001
        return set()


def list_voices(model: dict[str, Any] | None = None) -> tuple[list[VoiceInfo], str]:
    """All Kokoro voices (static list plus any extra cached ones), without loading weights."""
    repo_id = (model or {}).get("id") or DEFAULT_REPO
    cached = {v for v in _cached_voice_ids(repo_id) if _VOICE_RE.match(v)}
    if repo_id == DEFAULT_REPO:
        ids = list(KNOWN_VOICES) + sorted(cached - set(KNOWN_VOICES))
    else:
        # Other checkpoints (e.g. Kokoro-82M-v1.1-zh) ship a different voice set; the
        # v1.0 names don't exist there, so only offer what was downloaded with the model.
        ids = sorted(cached)
    default = DEFAULT_VOICE if DEFAULT_VOICE in ids else (ids[0] if ids else DEFAULT_VOICE)
    lang_order = list(LANGUAGES)

    def sort_key(v: str) -> tuple[int, int, str]:
        # Keep the default first, then group by language; inside, female before male.
        return (0 if v == default else 1, lang_order.index(v[0]) if v[0] in lang_order else 99, v)

    voices = [voice_info(v) for v in sorted(ids, key=sort_key)]
    return voices, default


def lang_code_for(voice: str, language: str | None) -> str:
    """KPipeline language code: an explicit `language` wins, else the voice's prefix."""
    if language:
        key = language.strip().lower()
        code = key if key in LANGUAGES else _LANGUAGE_ALIASES.get(key)
        if code:
            return code
    first = (voice or "").split(",")[0].strip()
    return first[0] if first and first[0] in LANGUAGES else "a"


class KokoroEngine(TTSEngine):
    sample_rate = SAMPLE_RATE

    def __init__(self, model: dict[str, Any]):
        super().__init__(model)
        self.repo_id = model.get("id") or DEFAULT_REPO
        self.kmodel = None
        self.pipelines: dict[str, Any] = {}

    # ------------------------------------------------------------------ lifecycle

    def load(self) -> None:
        from kokoro import KModel

        km = KModel(repo_id=self.repo_id).eval()
        try:
            km = km.to(self.device)
        except Exception as exc:  # noqa: BLE001
            log.warning("kokoro: cannot move to %s (%s); using cpu", self.device, exc)
            self.device = "cpu"
        self.kmodel = km
        self.pipelines = {}

    def unload(self) -> None:
        self.pipelines = {}
        self.kmodel = None
        super().unload()
        self.pipelines = {}

    def _move_to_cpu(self) -> None:
        log.warning("kokoro: falling back to cpu")
        self.device = "cpu"
        if self.kmodel is not None:
            self.kmodel = self.kmodel.to("cpu")
        else:
            self.load()

    def _pipeline(self, lang_code: str):
        pipe = self.pipelines.get(lang_code)
        if pipe is None:
            from kokoro import KPipeline

            try:
                pipe = KPipeline(lang_code=lang_code, repo_id=self.repo_id, model=self.kmodel)
            except ImportError as exc:
                raise RuntimeError(
                    f"{LANGUAGES[lang_code][1]} voices need extra language packages: {exc}"
                ) from exc
            self.pipelines[lang_code] = pipe
        return pipe

    # ------------------------------------------------------------------ voices

    def voices(self) -> list[VoiceInfo]:
        return list_voices(self.model_info)[0]

    def default_voice(self) -> str | None:
        return list_voices(self.model_info)[1]

    def _ensure_voice_file(self, voice: str) -> None:
        """Download `voices/<voice>.pt` if needed (KPipeline would too, but fail later)."""
        from huggingface_hub import hf_hub_download

        for v in voice.split(","):
            filename = f"voices/{v.strip()}.pt"
            try:
                hf_hub_download(repo_id=self.repo_id, filename=filename, local_files_only=True)
            except Exception:  # noqa: BLE001 - not cached yet
                log.info("kokoro: downloading voice %s", v)
                hf_hub_download(repo_id=self.repo_id, filename=filename)

    @staticmethod
    def _lang_for(voice: str, language: str | None) -> str:
        return lang_code_for(voice, language)

    # ------------------------------------------------------------------ synthesis

    def synthesize(
        self,
        text: str,
        voice: str | None = None,
        speed: float = 1.0,
        language: str | None = None,
        params: dict[str, Any] | None = None,
    ) -> tuple[np.ndarray, int]:
        # Kokoro's only setting is speed (KPipeline.__call__ takes text, voice, speed,
        # split_pattern, model), which arrives as `speed`; `params` has nothing else for it.
        text = (text or "").strip()
        if not text:
            return np.zeros(0, dtype=np.float32), SAMPLE_RATE
        voice = (voice or list_voices(self.model_info)[1]).strip()
        for v in voice.split(","):
            if not _VOICE_RE.match(v.strip()):
                raise ValueError(f"Unknown Kokoro voice '{v}'")
        lang = self._lang_for(voice, language)
        # Kokoro supports 0.5–2.0 natively; anything beyond is stretched afterwards.
        native = float(min(max(speed or 1.0, 0.5), 2.0))
        extra = (speed or 1.0) / native

        # Network/disk only: keep it outside the device lock so other models aren't blocked.
        self._ensure_voice_file(voice)

        def run() -> np.ndarray:
            pipe = self._pipeline(lang)
            chunks: list[np.ndarray] = []
            for result in pipe(text, voice=voice, speed=native, split_pattern=r"\n+"):
                if result.audio is not None:
                    chunks.append(to_mono_float32(result.audio))
            return np.concatenate(chunks) if chunks else np.zeros(0, dtype=np.float32)

        audio = self._run_with_fallback(run)
        return apply_speed(audio, extra), SAMPLE_RATE


# =============================================================================== capabilities
#
# Verified against kokoro 0.9.4 / misaki 0.9.4:
# - KPipeline.__call__(text, voice, speed, split_pattern, model): speed is the only synthesis knob.
#   KModel.forward_with_tokens divides predicted durations by `speed`. (The vocoder's tiny
#   phase noise is not a useful setting, so there is no seed.)
# - English voices ('a', 'b') go through misaki.en.G2P, whose preprocess() parses
#   LINK_REGEX `[text](feature)`: `/phonemes/` replaces the pronunciation, an integer or ±0.5
#   sets stress (apply_stress: +2 adds primary stress, +1 adds secondary or promotes
#   secondary to primary, -1 demotes primary to secondary, -2 removes all stress).
# - PUNCTS = ';:,.!?—…"“”' are kept as phonemes, which shapes pauses and intonation.
# - Other languages use EspeakG2P (e, f, h, i, p), JAG2P (j, needs pyopenjtalk) or ZHG2P
#   (z, needs jieba/cn2an/pypinyin): none of them parse the link markup.
# - The server joins single line breaks with spaces (server.chunk_text), so new lines are
#   not pauses by themselves.

_PHONEMES_US = "kˈOkəɹO"
_PHONEMES_GB = "kˈQkəɹQ"

# Starter text plus one phrasing sample for each non-English Kokoro language.
_NATIVE_SAMPLES: dict[str, tuple[str, str]] = {
    "e": ("¡Hola! Bienvenido a VoiceBox. Escribe cualquier texto y escúchalo con una voz natural. "
          "¿Probamos otra voz?",
          "¿Vienes con nosotros? ¡Qué buena noticia! Bueno, nos vemos mañana a las ocho."),
    "f": ("Bonjour ! Bienvenue dans VoiceBox. Écrivez un texte et écoutez-le avec une voix naturelle. "
          "On essaie une autre voix ?",
          "Tu viens avec nous ? Quelle bonne nouvelle ! Bon, on se voit demain à huit heures."),
    "h": ("नमस्ते! आपका स्वागत है। कोई भी पाठ लिखिए और उसे एक स्वाभाविक आवाज़ में सुनिए।",
          "क्या आप हमारे साथ चलेंगे? यह तो बहुत अच्छी खबर है! ठीक है, कल सुबह आठ बजे मिलते हैं।"),
    "i": ("Ciao! Benvenuto in VoiceBox. Scrivi un testo e ascoltalo con una voce naturale. "
          "Proviamo un'altra voce?",
          "Vieni con noi? Che bella notizia! Allora, ci vediamo domani alle otto."),
    "j": ("こんにちは！好きな文章を入力すると、自然な声で読み上げます。ほかの声も試してみてください。",
          "一緒に来ますか？それは素晴らしい知らせですね！では、また明日八時に会いましょう。"),
    "p": ("Olá! Bem-vindo ao VoiceBox. Digite qualquer texto e ouça com uma voz natural. "
          "Vamos testar outra voz?",
          "Você vem com a gente? Que notícia boa! Então, a gente se vê amanhã às oito."),
    "z": ("你好！输入任意文字，就能听到自然的朗读。要不要换个声音试试？",
          "你要和我们一起去吗？真是个好消息！那我们明天早上八点见。"),
}


def _english_samples(british: bool) -> list[dict[str, str]]:
    kokoro = _PHONEMES_GB if british else _PHONEMES_US
    siobhan = "ʃɪvˈɔːn" if british else "ʃəvˈɔn"
    return [
        P.sample("welcome", "Welcome", "hand.wave",
                 "Hello! Welcome to VoiceBox. Ready to try a little expression?\n\n"
                 "Wait... did you hear that? A question, an exclamation! Punctuation changes the delivery.\n\n"
                 f"This is [Kokoro](/{kokoro}/). I can stress [the](+2) next word, or [soften](-2) this one.\n\n"
                 "Try another voice, then change the speed and listen again."),
        P.sample("pronunciation", "Pronunciation", "character.phonetic",
                 f"Meet [Siobhan](/{siobhan}/) and [Nguyen](/wˈɪn/), the hosts of [Kokoro](/{kokoro}/) Radio."),
        P.sample("emphasis", "Emphasis", "textformat.size.larger",
                 "I didn't say [she](+2) took it. I said she took [it](+2)."),
        P.sample("soften", "Soften", "textformat.size.smaller",
                 "Well, it was [kind](-1) of a [long](-2) day, honestly."),
        P.sample("pauses", "Pauses", "ellipsis",
                 "Wait... listen. Do you hear that? It's getting closer — closer — and then, silence."),
        P.sample("intonation", "Intonation", "exclamationmark.bubble",
                 "We did it! We actually did it! Can you believe it?"),
        P.sample("numbers", "Numbers & dates", "number",
                 "Tickets are $12.50 each, and doors open at 7 PM on March 3rd, 2026."),
    ]


def capabilities(model: dict[str, Any], voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    """Settings and samples for a Kokoro voice (no weights, no torch)."""
    voice = (voice or "").strip() or list_voices(model)[1]
    code = lang_code_for(voice, language)
    parameters = [P.speed(help="Speaking rate. Kokoro changes the timing natively, so the pitch stays natural.")]
    if code in ("a", "b"):
        samples = _english_samples(code == "b")
    else:
        welcome, phrasing = _NATIVE_SAMPLES[code]
        samples = [
            P.sample("welcome", "Welcome", "hand.wave", welcome),
            P.sample("intonation", "Intonation", "exclamationmark.bubble", phrasing),
        ]
    return {"parameters": parameters, "samples": samples}
