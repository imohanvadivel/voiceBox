"""Model registry: curated defaults, support detection, Hub catalog search, installed models.

Every function here returns plain "Model" dicts shaped exactly as described in CONTRACT.md.
"""

from __future__ import annotations

import copy
import importlib.util
import json
import logging
import os
import re
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Iterable

from . import config

log = logging.getLogger("voicebox.registry")

Model = dict[str, Any]

TTS = "tts"
STT = "stt"

PIPELINE_TAGS = {
    TTS: "text-to-speech",
    STT: "automatic-speech-recognition",
}
TTS_PIPELINES = {"text-to-speech", "text-to-audio"}
STT_PIPELINES = {"automatic-speech-recognition"}

# Official Kokoro checkpoints the `kokoro` package can load (mirrors kokoro.KModel.MODEL_NAMES).
KOKORO_REPOS = {
    "hexgrad/Kokoro-82M": "kokoro-v1_0.pth",
    "hexgrad/Kokoro-82M-v1.1-zh": "kokoro-v1_1-zh.pth",
}

ENGINES_WITH_VOICES = {"kokoro", "bark", "speecht5"}

# --------------------------------------------------------------------------- companions
# Extra repos downloaded alongside a model. They are hidden from the installed list and
# their size is attributed to the parent model.
# Each entry: (repo_id, repo_type, allow_patterns or None for "auto-select").
SPEECHT5_VOCODER = "microsoft/speecht5_hifigan"
SPEECHT5_XVECTORS = "Matthijs/cmu-arctic-xvectors"
SPEECHT5_XVECTORS_FILE = "spkrec-xvect.zip"

ENGINE_COMPANIONS: dict[str, list[tuple[str, str, list[str] | None]]] = {
    "speecht5": [
        (SPEECHT5_VOCODER, "model", None),
        (SPEECHT5_XVECTORS, "dataset", [SPEECHT5_XVECTORS_FILE]),
    ],
}
COMPANION_REPOS = {repo for comps in ENGINE_COMPANIONS.values() for repo, _, _ in comps}


def companions_for(model: Model) -> list[tuple[str, str, list[str] | None]]:
    return list(ENGINE_COMPANIONS.get(model.get("engine") or "", []))


# --------------------------------------------------------------------------- curated

_CURATED: list[Model] = [
    # ---- text to speech
    {
        "id": "hexgrad/Kokoro-82M",
        "name": "Kokoro",
        "task": TTS,
        "engine": "kokoro",
        "description": "Fast, natural-sounding 82M model with dozens of voices. The best place to start.",
        "languages": ["en", "es", "fr", "hi", "it", "ja", "pt", "zh"],
        "size_bytes": 355_500_000,
        "recommended": True,
    },
    {
        "id": "facebook/mms-tts-eng",
        "name": "MMS English",
        "task": TTS,
        "engine": "vits",
        "description": "Meta's Massively Multilingual Speech VITS voice for English. Small and quick.",
        "languages": ["en"],
        "size_bytes": 145_300_000,
    },
    {
        "id": "microsoft/speecht5_tts",
        "name": "SpeechT5",
        "task": TTS,
        "engine": "speecht5",
        "description": "Microsoft SpeechT5 with HiFi-GAN vocoder and several built-in speakers.",
        "languages": ["en"],
        "size_bytes": 654_100_000,
    },
    {
        "id": "suno/bark-small",
        "name": "Bark Small",
        "task": TTS,
        "engine": "bark",
        "description": "Expressive generative speech with preset speakers. Slower, but very lively.",
        "languages": ["en", "de", "es", "fr", "hi", "it", "ja", "ko", "pl", "pt", "ru", "tr", "zh"],
        "size_bytes": 1_690_000_000,
    },
    {
        "id": "kakao-enterprise/vits-ljs",
        "name": "VITS LJSpeech",
        "task": TTS,
        "engine": "vits",
        "description": "Classic single-speaker English VITS trained on LJSpeech.",
        "languages": ["en"],
        "size_bytes": 145_400_000,
    },
    # ---- speech to text
    {
        "id": "openai/whisper-small",
        "name": "Whisper Small",
        "task": STT,
        "engine": "whisper",
        "description": "Accurate multilingual transcription with a good speed/quality balance.",
        "languages": ["multilingual"],
        "size_bytes": 972_000_000,
        "recommended": True,
    },
    {
        "id": "openai/whisper-tiny",
        "name": "Whisper Tiny",
        "task": STT,
        "engine": "whisper",
        "description": "Smallest Whisper. Very fast, good for quick notes.",
        "languages": ["multilingual"],
        "size_bytes": 156_000_000,
    },
    {
        "id": "openai/whisper-base",
        "name": "Whisper Base",
        "task": STT,
        "engine": "whisper",
        "description": "Small and fast multilingual Whisper.",
        "languages": ["multilingual"],
        "size_bytes": 295_000_000,
    },
    {
        "id": "openai/whisper-large-v3-turbo",
        "name": "Whisper Large v3 Turbo",
        "task": STT,
        "engine": "whisper",
        "description": "Near large-v3 accuracy at a fraction of the decoding cost.",
        "languages": ["multilingual"],
        "size_bytes": 1_622_000_000,
    },
    {
        "id": "distil-whisper/distil-large-v3",
        "name": "Distil-Whisper Large v3",
        "task": STT,
        "engine": "whisper",
        "description": "Distilled large-v3 for English: about 6x faster with similar accuracy.",
        "languages": ["en"],
        "size_bytes": 1_517_000_000,
    },
]

_CURATED_BY_ID: dict[str, Model] = {m["id"]: m for m in _CURATED}


def _base_model(model_id: str) -> Model:
    return {
        "id": model_id,
        "name": model_id.split("/")[-1],
        "task": None,
        "engine": None,
        "supported": False,
        "unsupported_reason": None,
        "installed": False,
        "size_bytes": None,
        "description": "",
        "languages": [],
        "downloads": None,
        "likes": None,
        "curated": False,
        "recommended": False,
        "has_voices": False,
    }


def _curated_model(model_id: str) -> Model | None:
    entry = _CURATED_BY_ID.get(model_id)
    if entry is None:
        return None
    model = _base_model(model_id)
    model.update(copy.deepcopy(entry))
    model["supported"] = True
    model["curated"] = True
    model["recommended"] = bool(entry.get("recommended", False))
    model["has_voices"] = model["engine"] in ENGINES_WITH_VOICES
    return model


def is_curated(model_id: str) -> bool:
    return model_id in _CURATED_BY_ID


# --------------------------------------------------------------------------- support detection

_NON_TRANSFORMERS_LIBS = {
    "coqui": "Coqui TTS",
    "tts": "Coqui TTS",
    "espnet": "ESPnet",
    "nemo": "NVIDIA NeMo",
    "speechbrain": "SpeechBrain",
    "onnx": "ONNX Runtime",
    "transformers.js": "Transformers.js",
    "gguf": "llama.cpp (GGUF)",
    "mlx": "MLX",
    "ctranslate2": "CTranslate2",
    "piper": "Piper",
    "f5-tts": "F5-TTS",
    "fish-speech": "Fish Speech",
    "pyannote-audio": "pyannote",
    "fairseq": "fairseq",
    "paddlenlp": "PaddleNLP",
    "openvino": "OpenVINO",
    "coreml": "Core ML",
    "whisperkit": "WhisperKit",
    "sherpa-onnx": "sherpa-onnx",
}

_FORMAT_ONLY_TAGS = {
    "gguf": "GGUF weights need llama.cpp, which VoiceBox doesn't use.",
    "mlx": "MLX-only weights aren't supported (VoiceBox runs transformers models).",
    "ctranslate2": "CTranslate2 weights aren't supported.",
    "coreml": "Core ML-only weights aren't supported.",
}


# Architectures the generic transformers pipelines can actually run (model_type values,
# mirroring transformers' TEXT_TO_WAVEFORM / TEXT_TO_SPECTROGRAM / CTC / SPEECH_SEQ_2_SEQ
# mappings minus models that need extra inputs such as a target language or a prompt).
# Kept static so listing models never imports transformers.
# (fastspeech2_conformer is left out: its tokenizer needs g2p_en, which isn't installed.)
PIPELINE_TTS_TYPES = {"musicgen", "musicgen_melody"}
PIPELINE_ASR_TYPES = {
    "wav2vec2", "wav2vec2-bert", "wav2vec2-conformer", "hubert", "wavlm", "data2vec-audio", "sew", "sew-d",
    "unispeech", "unispeech-sat", "mctct", "speech_to_text", "speech-encoder-decoder", "moonshine",
}

# Transformers 4.x uses librosa for Parakeet's mel filters. Older VoiceBox
# environments have it. Keep catalog lookup independent of heavyweight imports.
_HAS_LIBROSA = importlib.util.find_spec("librosa") is not None
_PARAKEET_REASON = "Parakeet CTC requires librosa, which isn't installed in this speech engine."

# Repos shared by ID may lack a pipeline tag or model_type. Infer only from
# known speech heads, never from a base encoder or an arbitrary model name.
_SPEECH_HEADS = {
    "VitsModel": "vits", "BarkModel": "bark", "SpeechT5ForTextToSpeech": "speecht5",
    "WhisperForConditionalGeneration": "whisper",
}


def detect_support(
    model_id: str,
    *,
    library_name: str | None = None,
    pipeline_tag: str | None = None,
    tags: Iterable[str] | None = None,
    gated: Any = False,
    model_type: str | None = None,
    architectures: Iterable[str] | None = None,
) -> dict[str, Any]:
    """Decide task/engine/support from cheap metadata.

    Returns {"task", "engine", "supported", "unsupported_reason", "experimental"}.
    """
    tag_set = {t.lower() for t in (tags or [])}
    lib = (library_name or "").lower() or None
    lower_id = model_id.lower()
    mtype = (model_type or "").lower() or None
    archs = [a for a in (architectures or []) if isinstance(a, str)]

    def result(task, engine, supported=True, reason=None, experimental=False):
        return {
            "task": task,
            "engine": engine if supported else engine,
            "supported": supported,
            "unsupported_reason": None if supported else reason,
            "experimental": experimental,
        }

    if not mtype and lib in {None, "transformers"}:
        mtype = next((_SPEECH_HEADS[a] for a in archs if a in _SPEECH_HEADS), None)

    # ---- task
    task: str | None = None
    if pipeline_tag in TTS_PIPELINES:
        task = TTS
    elif pipeline_tag in STT_PIPELINES:
        task = STT
    elif "kokoro" in lower_id:
        task = TTS
    elif mtype in {"vits", "bark", "speecht5"} and not any("SpeechToText" in a for a in archs):
        task = TTS
    elif mtype in {"whisper", "parakeet_ctc"} or any("ForCTC" in a or "SpeechToText" in a or "SpeechSeq2Seq" in a for a in archs):
        task = STT
    elif tag_set & TTS_PIPELINES:
        task = TTS
    elif tag_set & STT_PIPELINES:
        task = STT

    if task is None:
        return result(None, None, False, "Not a text-to-speech or speech-recognition model.")

    if gated and str(gated).lower() not in {"false", "none", ""}:
        return result(task, None, False, "Gated model: it requires accepting a license on huggingface.co.")

    # ---- Kokoro (dedicated package)
    if "kokoro" in lower_id:
        if model_id in KOKORO_REPOS:
            return result(TTS, "kokoro")
        return result(TTS, None, False,
                      "Only the official hexgrad Kokoro checkpoints are supported (this one is a different format).")

    for tag, reason in _FORMAT_ONLY_TAGS.items():
        if tag in tag_set and "transformers" not in tag_set and lib != "transformers":
            return result(task, None, False, reason)

    # Conversion orgs often keep the upstream "transformers" tags while shipping only
    # MLX / ONNX / CTranslate2 weights (e.g. mlx-community/whisper-tiny has weights.npz).
    owner = lower_id.split("/", 1)[0]
    if owner == "mlx-community" or lower_id.endswith(("-mlx", "_mlx")):
        return result(task, None, False, _FORMAT_ONLY_TAGS["mlx"])
    if owner in {"onnx-community", "xenova"} or lower_id.endswith(("-onnx", "_onnx")):
        return result(task, None, False, "ONNX-only weights aren't supported.")

    if "custom_code" in tag_set:
        return result(task, None, False, "Needs custom model code from the repo, which VoiceBox doesn't run.")

    is_transformers = lib == "transformers" or (lib is None and "transformers" in tag_set) or mtype is not None
    if not is_transformers:
        if lib:
            pretty = _NON_TRANSFORMERS_LIBS.get(lib, lib)
            return result(task, None, False, f"Requires the {pretty} library, which VoiceBox doesn't support yet.")
        if "onnx" in tag_set:
            return result(task, None, False, "ONNX-only weights aren't supported.")
        return result(task, None, False, "No transformers weights found for this model.")

    kinds = tag_set | ({mtype} if mtype else set())

    if task == TTS:
        if "vits" in kinds:
            return result(TTS, "vits")
        if "speecht5" in kinds:
            return result(TTS, "speecht5")
        if "bark" in kinds:
            return result(TTS, "bark")
        if kinds & PIPELINE_TTS_TYPES:
            return result(TTS, "transformers-tts", experimental=True)
        return result(TTS, None, False, _architecture_reason(mtype, "text-to-speech"))

    # STT
    if "parakeet_ctc" in kinds or "ParakeetForCTC" in archs:
        if not _HAS_LIBROSA:
            return result(STT, None, False, _PARAKEET_REASON)
        return result(STT, "transformers-asr")
    if "whisper" in kinds or (mtype is None and "whisper" in lower_id):
        return result(STT, "whisper")
    if kinds & PIPELINE_ASR_TYPES:
        return result(STT, "transformers-asr")
    return result(STT, None, False, _architecture_reason(mtype, "speech recognition"))


def _architecture_reason(model_type: str | None, what: str) -> str:
    if model_type:
        return f"The '{model_type}' architecture isn't supported by VoiceBox's {what} engines yet."
    return f"No supported transformers {what} architecture found in this repo."


# --------------------------------------------------------------------------- helpers

_ISO_639_1 = set(
    "aa ab af ak am an ar as av ay az ba be bg bh bi bm bn bo br bs ca ce ch co cr cs cu cv cy da de dv dz "
    "ee el en eo es et eu fa ff fi fj fo fr fy ga gd gl gn gu gv ha he hi ho hr ht hu hy hz ia id ie ig ii "
    "ik io is it iu ja jv ka kg ki kj kk kl km kn ko kr ks ku kv kw ky la lb lg li ln lo lt lu lv mg mh mi "
    "mk ml mn mr ms mt my na nb nd ne ng nl nn no nr nv ny oc oj om or os pa pi pl ps pt qu rm rn ro ru rw "
    "sa sc sd se sg si sk sl sm sn so sq sr ss st su sv sw ta te tg th ti tk tl tn to tr ts tt tw ty ug uk "
    "ur uz ve vi vo wa wo xh yi yo za zh zu".split()
)

_DTYPE_BYTES = {
    "F64": 8, "I64": 8, "F32": 4, "I32": 4, "U32": 4, "F16": 2, "BF16": 2, "I16": 2, "U16": 2,
    "F8_E4M3": 1, "F8_E5M2": 1, "I8": 1, "U8": 1, "BOOL": 1,
}


def _languages_from_tags(tags: Iterable[str]) -> list[str]:
    langs = [t for t in tags if t in _ISO_639_1]
    if len(langs) > 12:
        return ["multilingual"]
    return langs


def _size_from_safetensors(st: Any) -> int | None:
    params = getattr(st, "parameters", None) if st is not None else None
    if isinstance(st, dict):
        params = st.get("parameters")
    if not params:
        return None
    return int(sum(count * _DTYPE_BYTES.get(dtype.upper(), 4) for dtype, count in params.items()))


def _description_for(engine: str | None, experimental: bool) -> str:
    return {
        "kokoro": "Kokoro text-to-speech.",
        "vits": "VITS text-to-speech.",
        "speecht5": "SpeechT5 text-to-speech with built-in speakers.",
        "bark": "Bark generative speech with preset speakers.",
        "transformers-tts": "Experimental: runs through the generic transformers text-to-speech pipeline.",
        "whisper": "Whisper speech recognition.",
        "transformers-asr": "Speech recognition via the transformers ASR pipeline.",
    }.get(engine or "", "")


def _apply_detection(model: Model, det: dict[str, Any]) -> Model:
    model["task"] = det["task"]
    model["engine"] = det["engine"]
    model["supported"] = det["supported"]
    model["unsupported_reason"] = det["unsupported_reason"]
    model["has_voices"] = det["supported"] and det["engine"] in ENGINES_WITH_VOICES
    if not model.get("description"):
        model["description"] = _description_for(det["engine"], det["experimental"])
    return model


def model_from_hub_info(info: Any) -> Model:
    """Build a Model dict from a huggingface_hub ModelInfo (list_models / model_info)."""
    model_id = info.id
    curated = _curated_model(model_id)
    tags = list(getattr(info, "tags", None) or [])
    cfg = getattr(info, "config", None) or {}
    det = detect_support(
        model_id,
        library_name=getattr(info, "library_name", None),
        pipeline_tag=getattr(info, "pipeline_tag", None),
        tags=tags,
        gated=getattr(info, "gated", False),
        model_type=cfg.get("model_type") if isinstance(cfg, dict) else None,
        architectures=cfg.get("architectures") if isinstance(cfg, dict) else None,
    )
    if curated is not None:
        model = curated
    else:
        model = _apply_detection(_base_model(model_id), det)
        model["languages"] = _languages_from_tags(tags)
        model["size_bytes"] = _size_from_safetensors(getattr(info, "safetensors", None))
    model["downloads"] = getattr(info, "downloads", None)
    model["likes"] = getattr(info, "likes", None)
    return model


# --------------------------------------------------------------------------- metadata store

_meta_lock = threading.RLock()


def _load_metadata() -> dict[str, dict[str, Any]]:
    path = config.models_metadata_path()
    try:
        with path.open() as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except FileNotFoundError:
        return {}
    except Exception as exc:  # noqa: BLE001 - corrupt file: start fresh, keep a backup
        log.warning("could not read %s: %s", path, exc)
        try:
            path.replace(path.with_suffix(".json.bak"))
        except OSError:
            pass
        return {}


def _write_metadata(data: dict[str, dict[str, Any]]) -> None:
    path = config.models_metadata_path()
    tmp = path.with_suffix(".json.tmp")
    with tmp.open("w") as f:
        json.dump(data, f, indent=2, sort_keys=True)
    os.replace(tmp, path)


def save_metadata(model: Model, *, complete: bool) -> None:
    """Persist a model's metadata (called by downloads on start and completion)."""
    keep = {k: model.get(k) for k in ("id", "name", "task", "engine", "description", "languages",
                                      "supported", "unsupported_reason", "has_voices")}
    with _meta_lock:
        data = _load_metadata()
        entry = data.get(model["id"], {})
        entry.update(keep)
        entry["complete"] = complete
        entry["updated_at"] = time.time()
        data[model["id"]] = entry
        _write_metadata(data)
    invalidate_installed_cache()


def remove_metadata(model_id: str) -> None:
    with _meta_lock:
        data = _load_metadata()
        if data.pop(model_id, None) is not None:
            _write_metadata(data)
    invalidate_installed_cache()


def stored_metadata(model_id: str) -> dict[str, Any] | None:
    with _meta_lock:
        return _load_metadata().get(model_id)


# --------------------------------------------------------------------------- cache scanning

_INSTALLED_TTL = 2.0
_installed_lock = threading.Lock()
_installed_cache: tuple[float, dict[str, dict[str, Any]], int] | None = None

# downloads.py registers a callable returning ids with an active job; those are never "installed".
_active_download_ids = lambda: set()  # noqa: E731


def set_active_download_provider(fn) -> None:
    global _active_download_ids
    _active_download_ids = fn


def invalidate_installed_cache() -> None:
    global _installed_cache
    with _installed_lock:
        _installed_cache = None


def scan_cache():
    """huggingface_hub.scan_cache_dir over our hub cache, or None if it doesn't exist yet."""
    from huggingface_hub import scan_cache_dir
    from huggingface_hub.errors import CacheNotFound

    cache_dir = config.hf_hub_cache()
    try:
        return scan_cache_dir(cache_dir)
    except CacheNotFound:
        return None


def _cache_snapshot() -> tuple[dict[str, dict[str, Any]], int]:
    """{repo_id: {"size": bytes, "snapshot": Path|None, "repo_type": str}} for model+dataset repos."""
    global _installed_cache
    with _installed_lock:
        now = time.monotonic()
        if _installed_cache and now - _installed_cache[0] < _INSTALLED_TTL:
            return _installed_cache[1], _installed_cache[2]
    info = scan_cache()
    repos: dict[str, dict[str, Any]] = {}
    total = 0
    if info is not None:
        total = int(info.size_on_disk)
        for repo in info.repos:
            snapshot = None
            files = 0
            revs = sorted(repo.revisions, key=lambda r: r.last_modified, reverse=True)
            if revs:
                snapshot = Path(revs[0].snapshot_path)
                files = len(revs[0].files)
            key = repo.repo_id if repo.repo_type == "model" else f"{repo.repo_type}:{repo.repo_id}"
            repos[key] = {
                "size": int(repo.size_on_disk),
                "snapshot": snapshot,
                "files": files,
                "repo_type": repo.repo_type,
                "path": Path(repo.repo_path),
                "revisions": [r.commit_hash for r in repo.revisions],
            }
    with _installed_lock:
        _installed_cache = (time.monotonic(), repos, total)
    return repos, total


def cache_entry(repo_id: str, repo_type: str = "model") -> dict[str, Any] | None:
    repos, _ = _cache_snapshot()
    return repos.get(repo_id if repo_type == "model" else f"{repo_type}:{repo_id}")


def cache_total_bytes() -> int:
    return _cache_snapshot()[1]


def _companion_size(model: Model) -> int:
    total = 0
    for repo_id, repo_type, _ in companions_for(model):
        entry = cache_entry(repo_id, repo_type)
        if entry:
            total += entry["size"]
    return total


def _local_config(snapshot: Path | None) -> dict[str, Any]:
    if snapshot is None:
        return {}
    try:
        with (snapshot / "config.json").open() as f:
            cfg = json.load(f)
        return cfg if isinstance(cfg, dict) else {}
    except (OSError, ValueError):
        return {}


def _model_from_local(model_id: str, snapshot: Path | None) -> Model:
    """Best-effort Model for a cached repo that we have no stored metadata for."""
    cfg = _local_config(snapshot)
    det = detect_support(
        model_id,
        library_name="transformers" if cfg.get("model_type") else None,
        model_type=cfg.get("model_type"),
        architectures=cfg.get("architectures"),
    )
    return _apply_detection(_base_model(model_id), det)


def installed_models() -> list[Model]:
    """All fully downloaded models in the cache (companion repos excluded)."""
    repos, _ = _cache_snapshot()
    active = set(_active_download_ids() or ())
    with _meta_lock:
        meta = _load_metadata()
    result: list[Model] = []
    for key, entry in repos.items():
        if entry["repo_type"] != "model" or key in COMPANION_REPOS or key in active:
            continue
        if entry["files"] == 0:
            continue  # only partial blobs / nothing usable
        stored = meta.get(key)
        if stored is not None and not stored.get("complete", False):
            continue  # cancelled or failed download
        model = _resolve_known(key, stored, entry["snapshot"])
        model["installed"] = True
        model["size_bytes"] = entry["size"] + _companion_size(model)
        result.append(model)
    result.sort(key=lambda m: (m["task"] or "", not m["curated"], m["name"].lower()))
    return result


def installed_map() -> dict[str, Model]:
    return {m["id"]: m for m in installed_models()}


def is_installed(model_id: str) -> bool:
    return model_id in installed_map()


def _resolve_known(model_id: str, stored: dict[str, Any] | None, snapshot: Path | None) -> Model:
    curated = _curated_model(model_id)
    if curated is not None:
        return curated
    if stored:
        model = _base_model(model_id)
        for k, v in stored.items():
            if k in model:
                model[k] = v
        # A reinstall keeps models.json and weights, but can remove librosa.
        if model["engine"] == "transformers-asr" and not _HAS_LIBROSA:
            cfg = _local_config(snapshot)
            if cfg.get("model_type") == "parakeet_ctc" or "ParakeetForCTC" in (cfg.get("architectures") or []):
                model.update(supported=False, engine=None, unsupported_reason=_PARAKEET_REASON)
        return model
    return _model_from_local(model_id, snapshot)


# --------------------------------------------------------------------------- lookup

def _hub_api():
    from huggingface_hub import HfApi

    _configure_hub_http()
    return HfApi()


_hub_http_ready = False


def _configure_hub_http() -> None:
    """Give in-process Hub requests that set no timeout of their own a socket timeout.

    huggingface_hub 0.x sends listing requests (and their Link-header pages) without one, so on a
    network that drops packets a catalog worker blocked forever and kept its slot: four of them
    turned every later search offline, even after the network came back. Connect and read now
    fail after HF_HUB_ETAG_TIMEOUT / HF_HUB_DOWNLOAD_TIMEOUT (10s each by default).
    """
    global _hub_http_ready
    if _hub_http_ready:
        return
    _hub_http_ready = True
    try:
        from huggingface_hub import configure_http_backend, constants
        from huggingface_hub.utils._http import _default_backend_factory
    except ImportError:  # huggingface_hub 1.x has no requests backend to configure
        return
    timeout = (constants.HF_HUB_ETAG_TIMEOUT, constants.HF_HUB_DOWNLOAD_TIMEOUT)

    def factory():
        session = _default_backend_factory()  # keeps the Hub's offline mode and request ids
        send = session.send

        def send_with_timeout(request, **kwargs):
            if kwargs.get("timeout") is None:
                kwargs["timeout"] = timeout
            return send(request, **kwargs)

        session.send = send_with_timeout
        return session

    configure_http_backend(backend_factory=factory)


_info_cache: dict[str, tuple[float, Model]] = {}
_info_lock = threading.Lock()
_INFO_TTL = 600.0
_INFO_CACHE_LIMIT = 128


def _prune_cache(cache: dict, ttl: float, limit: int) -> None:
    """Caller holds the cache's lock. TTL alone doesn't release unused entries."""
    cutoff = time.monotonic() - ttl
    for key in [key for key, value in cache.items() if value[0] <= cutoff]:
        del cache[key]
    while len(cache) > limit:
        del cache[next(iter(cache))]


def fetch_hub_model(model_id: str) -> Model | None:
    """Look a repo up on the Hub (cached). None if offline or not found."""
    with _info_lock:
        _prune_cache(_info_cache, _INFO_TTL, _INFO_CACHE_LIMIT)
        hit = _info_cache.get(model_id)
        if hit and time.monotonic() - hit[0] < _INFO_TTL:
            return copy.deepcopy(hit[1])
    try:
        info = _hub_api().model_info(
            model_id,
            timeout=_CATALOG_TIMEOUT,
            expand=["downloads", "likes", "library_name", "pipeline_tag", "tags", "gated", "safetensors", "config"],
        )
    except Exception as exc:  # noqa: BLE001 - offline / 404 / auth
        log.info("model_info(%s) failed: %s", model_id, exc)
        return None
    model = model_from_hub_info(info)
    with _info_lock:
        _info_cache[model_id] = (time.monotonic(), model)
        _prune_cache(_info_cache, _INFO_TTL, _INFO_CACHE_LIMIT)
    return copy.deepcopy(model)


def get_model(model_id: str, *, allow_network: bool = True) -> Model | None:
    """Resolve any model id to a Model dict with `installed`/`size_bytes` filled in."""
    installed = installed_map()
    if model_id in installed:
        return installed[model_id]
    model = _curated_model(model_id)
    if model is None:
        stored = stored_metadata(model_id)
        # Incomplete downloads have no reliable local config. Recheck their
        # architecture on the Hub before offering to resume in a smaller runtime.
        if stored and (_HAS_LIBROSA or stored.get("engine") != "transformers-asr"):
            model = _resolve_known(model_id, stored, None)
    if model is None and allow_network:
        model = fetch_hub_model(model_id)
    if model is None:
        entry = cache_entry(model_id)
        if entry is not None:
            model = _model_from_local(model_id, entry["snapshot"])
    if model is not None:
        model["installed"] = False
    return model


def curated_models() -> list[Model]:
    installed = installed_map()
    out = []
    for entry in _CURATED:
        model = installed.get(entry["id"]) or _curated_model(entry["id"])
        out.append(model)
    return out


def recommended_model_id(task: str) -> str | None:
    for entry in _CURATED:
        if entry["task"] == task and entry.get("recommended"):
            return entry["id"]
    return None


# --------------------------------------------------------------------------- catalog
#
# The catalog is a server-side, cursor-paged view of the Hub listing. Each distinct query
# (task, search, sort, supported_only) owns one `_CatalogQuery`: a lazily consumed
# `list_models` iterator (the Hub paginates via Link headers, ~1000 rows per HTTP page) plus
# the matches pulled so far. A page request pulls from the iterator until the page is full,
# the Hub is exhausted, or the per-request deadline passes. Cursors are "<query id>:<offset>";
# when a query expired or failed, the offset is re-derived by replaying the same listing.

_CATALOG_TTL = 600.0
_catalog_lock = threading.Lock()
# query id -> (last used, _CatalogQuery)
_catalog_cache: dict[str, tuple[float, "_CatalogQuery"]] = {}
# (task, search, sort, supported_only) -> query id, so first pages are shared.
_catalog_keys: dict[tuple, str] = {}
_CATALOG_CACHE_LIMIT = 32
_catalog_workers = threading.BoundedSemaphore(4)

_SORT_KEYS = {"downloads": "downloads", "likes": "likes", "trending": "trending_score"}
# `config` is part of the listing response (no per-repo request) and gives the model_type.
_EXPAND = ["downloads", "likes", "library_name", "pipeline_tag", "tags", "gated", "safetensors", "config"]
CATALOG_PAGE_LIMIT = 200


class CatalogUnavailable(Exception):
    pass


# huggingface_hub's listing requests have no timeout: on a network that drops packets
# (captive portal, VPN down) they hang far past the app's request timeout instead of
# failing fast into the offline fallback.
_CATALOG_TIMEOUT = 12.0


def _with_deadline(fn, timeout: float):
    """Run `fn` in a daemon thread; raise CatalogUnavailable if it fails or overruns."""
    workers = _catalog_workers
    if not workers.acquire(blocking=False):
        raise CatalogUnavailable("Hugging Face requests are still pending. Try again shortly.")
    box: dict[str, Any] = {}

    def run() -> None:
        try:
            box["value"] = fn()
        except BaseException as exc:  # noqa: BLE001 - re-raised below
            box["error"] = exc
        finally:
            workers.release()

    worker = threading.Thread(target=run, name="hub-catalog", daemon=True)
    try:
        worker.start()
    except BaseException:
        workers.release()
        raise
    worker.join(timeout)
    if worker.is_alive():
        raise CatalogUnavailable(f"Hugging Face did not respond within {timeout:.0f}s")
    if "error" in box:
        raise CatalogUnavailable(str(box["error"])) from box["error"]
    return box["value"]


def _matches(model: Model, task: str | None, search: str | None) -> bool:
    if task and model.get("task") != task:
        return False
    if search:
        q = search.lower()
        return q in model["id"].lower() or q in (model.get("name") or "").lower()
    return True


class _CatalogQuery:
    """One Hub listing consumed page by page. `items` only grows; `lock` serializes pulls."""

    def __init__(self, query_id: str, task: str, search: str | None, sort: str, supported_only: bool):
        self.id = query_id
        self.task = task
        self.search = search
        self.sort = sort
        self.supported_only = supported_only
        self.lock = threading.Lock()
        self.items: list[Model] = []
        self.seen: set[str] = set()
        self.iterator = None
        self.exhausted = False
        self.failed = False
        if supported_only:
            # Runnable models that aren't tagged `transformers` (the official Kokoro checkpoints)
            # never come back from the filtered listing, so they lead the first page when they match.
            for repo_id in KOKORO_REPOS:
                # Curated entry, stored metadata, or detection by id: no Hub request.
                model = _resolve_known(repo_id, stored_metadata(repo_id), None)
                if _matches(model, task, search):
                    self._keep(model)

    def _listing_args(self) -> dict[str, Any]:
        args: dict[str, Any] = {
            "pipeline_tag": PIPELINE_TAGS[self.task],
            "search": self.search or None,
            "sort": _SORT_KEYS.get(self.sort, "downloads"),
            "expand": _EXPAND,
        }
        if self.supported_only:
            # Ask the Hub for transformers repos only: GGUF / MLX / ONNX / Coqui rows would all be
            # filtered out anyway and otherwise crowd out the runnable ones.
            args["filter"] = "transformers"
        return args

    def _keep(self, model: Model) -> None:
        if model["id"] in self.seen or model["id"] in COMPANION_REPOS:
            return
        if self.supported_only and not (model.get("supported") and model.get("task") == self.task):
            return
        self.seen.add(model["id"])
        self.items.append(model)

    def pull(self, want: int, stop: threading.Event) -> None:
        """Consume the Hub iterator until `want` items are collected (runs in a worker thread)."""
        with self.lock:
            if self.failed:
                # Failed while this request waited for the lock: report it, not an empty page.
                raise CatalogUnavailable("Hugging Face request failed. Try again.")
            if stop.is_set() or self.exhausted:
                return
            try:
                if self.iterator is None:
                    self.iterator = iter(_hub_api().list_models(**self._listing_args()))
                while len(self.items) < want and not stop.is_set():
                    try:
                        info = next(self.iterator)
                    except StopIteration:
                        self.exhausted = True
                        self.iterator = None
                        return
                    self._keep(model_from_hub_info(info))
            except BaseException:
                # A broken generator can't be resumed; later cursors re-derive from scratch.
                self.failed = True
                self.iterator = None
                raise


def _catalog_query(task: str, search: str | None, sort: str, supported_only: bool,
                   query_id: str | None) -> _CatalogQuery:
    """The live query for a cursor's id, or the shared one for these parameters."""
    key = (task, (search or "").strip().lower(), sort, supported_only)
    with _catalog_lock:
        _prune_cache(_catalog_cache, _CATALOG_TTL, _CATALOG_CACHE_LIMIT)
        for stale in [k for k, qid in _catalog_keys.items() if qid not in _catalog_cache]:
            del _catalog_keys[stale]
        query = None
        for qid in (query_id, _catalog_keys.get(key)):
            hit = _catalog_cache.get(qid) if qid else None
            if hit and not hit[1].failed and (hit[1].task, (hit[1].search or "").lower(),
                                               hit[1].sort, hit[1].supported_only) == key:
                query = hit[1]
                break
        if query is None:
            query = _CatalogQuery(uuid.uuid4().hex[:16], task, (search or "").strip() or None, sort, supported_only)
        _catalog_cache.pop(query.id, None)  # re-insert so pruning drops the least recently used
        _catalog_cache[query.id] = (time.monotonic(), query)
        _catalog_keys[key] = query.id
        _prune_cache(_catalog_cache, _CATALOG_TTL, _CATALOG_CACHE_LIMIT)
    return query


def _parse_cursor(cursor: str | None) -> tuple[str | None, int]:
    if not cursor:
        return None, 0
    qid, _, offset = cursor.partition(":")
    try:
        return (qid or None), max(0, int(offset))
    except ValueError:
        raise ValueError("Invalid cursor.") from None


def catalog_page(task: str, search: str | None, sort: str, supported_only: bool, limit: int,
                 cursor: str | None = None, timeout: float | None = None) -> tuple[list[Model], str | None]:
    """One page of the Hub listing plus the cursor of the next page (None when exhausted).

    Raises CatalogUnavailable when the Hub can't be reached and nothing could be collected.
    A deadline hit with a partial page returns that page and a cursor to continue from.
    """
    query_id, offset = _parse_cursor(cursor)
    query = _catalog_query(task, search, sort, supported_only, query_id)
    want = offset + limit
    if len(query.items) < want and not query.exhausted:
        stop = threading.Event()
        try:
            _with_deadline(lambda: query.pull(want, stop), _CATALOG_TIMEOUT if timeout is None else timeout)
        except CatalogUnavailable:
            stop.set()
            if len(query.items) <= offset:
                raise
        finally:
            stop.set()
    page = [copy.deepcopy(m) for m in query.items[offset:want]]
    end = offset + len(page)
    done = query.exhausted and end >= len(query.items)
    return page, (None if done else f"{query.id}:{end}")


def catalog(
    task: str = TTS,
    search: str | None = None,
    limit: int = 50,
    supported_only: bool = False,
    sort: str = "downloads",
    cursor: str | None = None,
) -> dict[str, Any]:
    """Search the Hub. Returns {"models": [...], "next_cursor": str | None, "offline": bool}."""
    if task not in PIPELINE_TAGS:
        raise ValueError(f"Unknown task '{task}'. Use 'tts' or 'stt'.")
    limit = max(1, min(int(limit), CATALOG_PAGE_LIMIT))
    installed = installed_map()
    try:
        deadline = time.monotonic() + _CATALOG_TIMEOUT
        # An exact repo can be absent from list_models (e.g. a missing pipeline tag).
        # Preserve normal substring search if the user is still typing an owner/name.
        if not cursor and search and valid_repo_id(search):
            exact = _with_deadline(lambda: get_model(search), _CATALOG_TIMEOUT)
            if exact:
                # The Hub can resolve an alias or corrected case to a local repo.
                exact = installed.get(exact["id"], exact)
                notice = None
                if not exact["supported"] and (supported_only or exact["task"] != task):
                    notice = exact["unsupported_reason"] or "This model is not supported."
                elif exact["task"] != task:
                    target = "Speech to Text" if exact["task"] == STT else "Text to Speech"
                    notice = f"Switch to {target} to use this model."
                return {"models": [] if notice else [exact], "next_cursor": None, "offline": False, "notice": notice}

        models, next_cursor = catalog_page(task, search, sort, supported_only, limit, cursor,
                                            timeout=max(0.0, deadline - time.monotonic()))
        offline = False
    except CatalogUnavailable as exc:
        log.info("catalog offline: %s", exc)
        offline = True
        if cursor:
            # A later page failed: keep the cursor so the app can retry from the same spot.
            models, next_cursor = [], cursor
        else:
            seen: dict[str, Model] = {}
            for m in list(installed.values()) + [_curated_model(e["id"]) for e in _CURATED]:
                if m["id"] not in seen and _matches(m, task, search) and (m["supported"] or not supported_only):
                    seen[m["id"]] = m
            models, next_cursor = list(seen.values()), None

    for model in models:
        if model["id"] in installed:
            model["installed"] = True
            model["size_bytes"] = installed[model["id"]]["size_bytes"]
        else:
            model["installed"] = False
    return {"models": models, "next_cursor": next_cursor, "offline": offline}


def clear_caches() -> None:
    """Drop all in-memory caches (used by tests)."""
    invalidate_installed_cache()
    with _catalog_lock:
        _catalog_cache.clear()
        _catalog_keys.clear()
    with _info_lock:
        _info_cache.clear()


_REPO_ID_RE = re.compile(r"^[A-Za-z0-9][\w.\-]*/[\w.\-]+$")


def valid_repo_id(model_id: str) -> bool:
    return bool(_REPO_ID_RE.match(model_id or "")) and ".." not in model_id
