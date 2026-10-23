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
        if language:
            key = language.strip().lower()
            code = key if key in LANGUAGES else _LANGUAGE_ALIASES.get(key)
            if code:
                return code
        first = voice.split(",")[0].strip()
        return first[0] if first and first[0] in LANGUAGES else "a"

    # ------------------------------------------------------------------ synthesis

    def synthesize(
        self,
        text: str,
        voice: str | None = None,
        speed: float = 1.0,
        language: str | None = None,
    ) -> tuple[np.ndarray, int]:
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
