"""Inference engines and a small thread-safe LRU cache of loaded engines.

Public API (used by server.py):

    get_engine(model: dict) -> TTSEngine | STTEngine   # loads on first use
    unload(model_id: str) -> bool
    unload_all() -> None
    loaded_model_ids() -> list[str]
    list_voices(model: dict) -> (list[voice dict], default voice id | None)
    capabilities(model, voice, language) -> dict    # settings schema, samples
    validate_params(model, params, voice, language) -> dict   # raises ParamError
    is_supported_engine(name) -> bool

`model` is the contract's Model object; only `id` and `engine` are required.
"""

from __future__ import annotations

import logging
import threading
from collections import OrderedDict
from typing import Any, Callable

from .base import DEVICE_LOCK, Engine, STTEngine, TTSEngine, VoiceInfo, free_device_memory
from ..params import ParamError

log = logging.getLogger("voicebox.engines")

MAX_LOADED = 2

TTS_ENGINES = ("kokoro", "vits", "speecht5", "bark", "transformers-tts")
STT_ENGINES = ("whisper", "transformers-asr")
ENGINE_NAMES = TTS_ENGINES + STT_ENGINES

__all__ = [
    "ENGINE_NAMES", "MAX_LOADED", "STT_ENGINES", "TTS_ENGINES", "Engine", "ParamError", "STTEngine",
    "TTSEngine", "capabilities", "get_engine", "is_supported_engine", "list_voices", "loaded_model_ids",
    "unload", "unload_all", "validate_params",
]


def _engine_factory(name: str) -> Callable[[dict[str, Any]], Engine]:
    # Imported lazily so that listing models never pays for torch/transformers imports.
    if name == "kokoro":
        from .kokoro_engine import KokoroEngine

        return KokoroEngine
    if name in ("vits", "speecht5", "bark", "transformers-tts"):
        from . import transformers_tts as t

        return {"vits": t.VitsEngine, "speecht5": t.SpeechT5Engine, "bark": t.BarkEngine,
                "transformers-tts": t.PipelineTTSEngine}[name]
    if name in STT_ENGINES:
        from . import whisper_engine as w

        return w.WhisperEngine if name == "whisper" else w.PipelineASREngine
    raise ValueError(f"Unsupported engine: {name!r}")


def is_supported_engine(name: str | None) -> bool:
    return name in ENGINE_NAMES


# --------------------------------------------------------------------------- cache

_cache: "OrderedDict[str, Engine]" = OrderedDict()
_cache_lock = threading.Lock()
# Serialize cache misses so concurrent model loads cannot each reserve the same
# cache slot and temporarily keep more than MAX_LOADED models in device memory.
_load_lock = threading.Lock()


def _evict_locked(keep: int) -> list[Engine]:
    """Pop least-recently-used engines until at most `keep` remain. Caller holds _cache_lock."""
    evicted = []
    while len(_cache) > keep:
        _, engine = _cache.popitem(last=False)
        evicted.append(engine)
    return evicted


def _dispose(engines: list[Engine]) -> None:
    for engine in engines:
        log.info("unloading %s", engine.model_id)
        # Wait for an in-flight request on this engine to finish before freeing it.
        with engine._lock:
            try:
                engine.unload()
            except Exception as exc:  # noqa: BLE001
                log.warning("error unloading %s: %s", engine.model_id, exc)
            # A request may still hold this engine (fetched just before eviction);
            # it reloads on use instead of crashing on cleared weights.
            engine._evicted = True
    if engines:
        free_device_memory()


def get_engine(model: dict[str, Any]) -> Engine:
    """Return a loaded engine for `model`, loading (and LRU-evicting) as needed."""
    model_id = model.get("id")
    name = model.get("engine")
    if not model_id:
        raise ValueError("Model has no id")
    if not is_supported_engine(name):
        raise ValueError(f"Model {model_id} is not supported (engine={name!r})")

    with _cache_lock:
        engine = _cache.get(model_id)
        if engine is not None and type(engine) is _engine_factory(name):
            _cache.move_to_end(model_id)
            return engine

    with _load_lock:
        with _cache_lock:
            engine = _cache.get(model_id)
            if engine is not None and type(engine) is _engine_factory(name):
                _cache.move_to_end(model_id)
                return engine
            stale = [_cache.pop(model_id)] if engine is not None else []
            # Make room *before* loading so peak memory stays bounded.
            stale += _evict_locked(MAX_LOADED - 1)
        _dispose(stale)

        engine = _engine_factory(name)(model)
        log.info("loading %s (%s) on %s", model_id, name, engine.device)
        try:
            with engine._lock, DEVICE_LOCK:
                try:
                    engine.load()
                except Exception as exc:
                    if engine.device == "cpu":
                        raise
                    log.warning("loading %s on %s failed (%s); retrying on cpu", model_id, engine.device, exc)
                    engine.unload()
                    engine.device = "cpu"
                    engine.load()
        except Exception:
            # Release partially loaded weights on both device and CPU failures.
            _dispose([engine])
            raise

        with _cache_lock:
            _cache[model_id] = engine
            _cache.move_to_end(model_id)
            evicted = _evict_locked(MAX_LOADED)
        _dispose(evicted)
        return engine


def unload(model_id: str) -> bool:
    """Unload a model if it's loaded. Returns True when something was unloaded."""
    with _cache_lock:
        engine = _cache.pop(model_id, None)
    if engine is None:
        return False
    _dispose([engine])
    return True


def unload_all() -> None:
    with _cache_lock:
        engines = list(_cache.values())
        _cache.clear()
    _dispose(engines)


def loaded_model_ids() -> list[str]:
    """Loaded model ids, least- to most-recently used."""
    with _cache_lock:
        return list(_cache)


# --------------------------------------------------------------------------- voices


def list_voices(model: dict[str, Any]) -> tuple[list[VoiceInfo], str | None]:
    """Voices for a model, without loading weights. Empty list for single-voice models."""
    name = model.get("engine")
    if name == "kokoro":
        from .kokoro_engine import list_voices as kokoro_voices

        return kokoro_voices(model)
    if name == "speecht5":
        from .transformers_tts import SPEECHT5_DEFAULT_VOICE, SPEECHT5_VOICES

        return [dict(v) for v in SPEECHT5_VOICES], SPEECHT5_DEFAULT_VOICE
    if name == "bark":
        from .transformers_tts import BARK_DEFAULT_VOICE, bark_voices

        return bark_voices(), BARK_DEFAULT_VOICE
    return [], None


# --------------------------------------------------------------------------- capabilities


def _describer(name: str | None) -> Callable[..., dict[str, Any]]:
    # The engine modules import only numpy at module level; torch stays unloaded.
    if name == "kokoro":
        from .kokoro_engine import capabilities as describe
    elif name in ("vits", "speecht5", "bark", "transformers-tts"):
        from . import transformers_tts as t

        describe = {"vits": t.vits_capabilities, "speecht5": t.speecht5_capabilities,
                    "bark": t.bark_capabilities, "transformers-tts": t.pipeline_capabilities}[name]
    elif name in STT_ENGINES:
        from . import whisper_engine as w

        describe = w.whisper_capabilities if name == "whisper" else w.asr_capabilities
    else:
        raise ValueError(f"Unsupported engine: {name!r}")
    return describe


def capabilities(model: dict[str, Any], voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    """What a model's engine honours, resolved for a voice and language. Never loads weights."""
    name = model.get("engine")
    model_id = model["id"]
    described = _describer(name)(model, voice=voice or None, language=language or None)
    return {
        "model_id": model_id,
        "engine": name,
        "task": model.get("task") or ("tts" if name in TTS_ENGINES else "stt"),
        "parameters": described["parameters"],
        "samples": described["samples"],
    }


def validate_params(model: dict[str, Any], params: Any, voice: str | None = None,
                    language: str | None = None) -> dict[str, Any]:
    """Validate request `params` against the model's schema; returns cleaned values."""
    from ..params import validate

    if params is None or params == {}:
        return {}
    schema = _describer(model.get("engine"))(model, voice=voice or None, language=language or None)["parameters"]
    return validate(params, schema, model.get("name") or model.get("id") or "this model")
