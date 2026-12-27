"""VoiceBox HTTP API (FastAPI).

Run with: python -m voicebox_backend.server --port 47860
Prints `VOICEBOX_READY port=<port>` to stdout once listening on 127.0.0.1.
"""

from __future__ import annotations

from . import config

config.ensure_env()  # must run before huggingface_hub / transformers are imported

import argparse  # noqa: E402
import asyncio  # noqa: E402
import inspect  # noqa: E402
import io  # noqa: E402
import logging  # noqa: E402
import os  # noqa: E402
import platform  # noqa: E402
import re  # noqa: E402
import shutil  # noqa: E402
import signal  # noqa: E402
import sys  # noqa: E402
import tempfile  # noqa: E402
import threading  # noqa: E402
import time  # noqa: E402
from contextlib import asynccontextmanager  # noqa: E402
from typing import Any, Callable, TypeVar  # noqa: E402

import numpy as np  # noqa: E402
from fastapi import FastAPI, File, Form, HTTPException, Request, UploadFile  # noqa: E402
from fastapi.concurrency import run_in_threadpool  # noqa: E402
from fastapi.exceptions import RequestValidationError  # noqa: E402
from fastapi.responses import JSONResponse, Response  # noqa: E402
from pydantic import BaseModel, Field  # noqa: E402

from . import __version__, registry, runtime  # noqa: E402
from .params import ParamError, parse_json_object  # noqa: E402
from .downloads import DownloadError, manager as downloads  # noqa: E402
from .locks import KeyedLocks  # noqa: E402

log = logging.getLogger("voicebox.server")

T = TypeVar("T")

STT_SAMPLE_RATE = 16000
MAX_TTS_CHARS = 100_000
CHUNK_CHARS = 400
CHUNK_PAUSE_SECONDS = 0.12


# --------------------------------------------------------------------------- engines access

def _engines():
    """Import lazily so the server starts (and tests can stub) without heavy imports."""
    from . import engines

    return engines


_model_locks = KeyedLocks()
_inference_lock = threading.Lock()
# model id -> time.monotonic() when a request on it last finished (or started).
_last_used: dict[str, float] = {}
_idle_wakeup = threading.Event()


async def _run_locked(model_id: str, fn: Callable[[], T]) -> T:
    def call() -> T:
        # Keep model lookup and use together. Another request must not evict an
        # engine before its first forward pass and trigger an uncached reload.
        with _model_locks.hold(model_id), _inference_lock:
            _last_used[model_id] = time.monotonic()
            try:
                return fn()
            finally:
                _last_used[model_id] = time.monotonic()
                _idle_wakeup.set()

    return await run_in_threadpool(call)


def unload_idle_models(now: float | None = None) -> tuple[list[str], float | None]:
    """Unload models unused for `config.idle_unload_seconds()`.

    Returns (unloaded ids, seconds until the next model could expire or None if nothing is loaded).
    Takes the same locks as requests, so a model is never unloaded mid-request.
    """
    limit = config.idle_unload_seconds()
    engines_mod = sys.modules.get(f"{__package__}.engines")
    if limit <= 0 or engines_mod is None:  # engines never imported: nothing can be loaded
        return [], None
    unloaded: list[str] = []
    next_due: float | None = None
    for model_id in list(engines_mod.loaded_model_ids()):
        now_ = time.monotonic() if now is None else now
        last = _last_used.setdefault(model_id, now_)
        remaining = limit - (now_ - last)
        if remaining > 0:
            next_due = remaining if next_due is None else min(next_due, remaining)
            continue
        with _model_locks.hold(model_id), _inference_lock:
            # Re-check under the request locks: a request may have just used it.
            if (time.monotonic() if now is None else now) - _last_used.get(model_id, 0.0) < limit:
                continue
            engines_mod.unload(model_id)
            log.info("unloaded %s after %.0f idle minutes", model_id, limit / 60)
            unloaded.append(model_id)
            _last_used.pop(model_id, None)
    return unloaded, next_due


def _start_idle_unloader() -> None:
    """Background thread that sleeps until the next model could expire; no work while idle."""
    def run() -> None:
        while True:
            try:
                _, next_due = unload_idle_models()
            except Exception as exc:  # noqa: BLE001 - keep the thread alive
                log.warning("idle unload failed: %s", exc)
                next_due = 60.0
            # Woken early by requests (they may have loaded a model); otherwise sleep until due.
            _idle_wakeup.wait(timeout=max(5.0, next_due + 1.0) if next_due is not None else None)
            _idle_wakeup.clear()

    threading.Thread(target=run, name="idle-unloader", daemon=True).start()


# --------------------------------------------------------------------------- app

@asynccontextmanager
async def _lifespan(app: FastAPI):
    yield
    downloads.cancel_all()
    try:
        _engines().unload_all()
    except Exception:  # noqa: BLE001 - shutting down anyway
        pass


app = FastAPI(title="VoiceBox Backend", version=__version__, lifespan=_lifespan)


@app.exception_handler(RequestValidationError)
async def _validation_error(_: Request, exc: RequestValidationError):
    parts = []
    for err in exc.errors():
        loc = ".".join(str(p) for p in err.get("loc", []) if p not in ("body", "query", "path"))
        parts.append(f"{loc}: {err.get('msg')}" if loc else str(err.get("msg")))
    return JSONResponse(status_code=422, content={"detail": "; ".join(parts) or "Invalid request"})


@app.exception_handler(HTTPException)
async def _http_error(_: Request, exc: HTTPException):
    detail = exc.detail if isinstance(exc.detail, str) else str(exc.detail)
    return JSONResponse(status_code=exc.status_code, content={"detail": detail}, headers=exc.headers)


@app.exception_handler(Exception)
async def _unhandled_error(_: Request, exc: Exception):
    log.exception("unhandled error")
    return JSONResponse(status_code=500, content={"detail": f"Internal error: {exc}"})


# --------------------------------------------------------------------------- health

_torch_version: str | None = None


def _torch_info() -> str | None:
    """Installed torch version, read from package metadata: importing torch costs ~160 MB."""
    global _torch_version
    if _torch_version is None:
        try:
            from importlib.metadata import version

            _torch_version = version("torch").split("+")[0]
        except Exception:  # noqa: BLE001 - not installed
            _torch_version = ""
    return _torch_version or None


@app.get("/health")
async def health() -> dict[str, Any]:
    return {
        "status": "ok",
        "version": __version__,
        "device": config.reported_device(),
        "python": platform.python_version(),
        "torch": _torch_info(),
        "instance_id": runtime.INSTANCE_ID,
        "background": os.environ.get("VOICEBOX_BACKGROUND_SERVICE") == "1",
    }


# --------------------------------------------------------------------------- models

def _require_model(model_id: str, *, installed: bool = False, allow_network: bool = True) -> dict[str, Any]:
    model = registry.get_model(model_id, allow_network=allow_network)
    if model is None:
        raise HTTPException(404, f"Unknown model '{model_id}'.")
    if installed and not model.get("installed"):
        raise HTTPException(409, f"'{model.get('name') or model_id}' is not downloaded yet. Download it from Models first.")
    if installed and not model.get("supported"):
        raise HTTPException(400, model.get("unsupported_reason") or "This model isn't supported.")
    return model


@app.get("/models/installed")
async def models_installed() -> dict[str, Any]:
    return {"models": await run_in_threadpool(registry.installed_models)}


@app.get("/models/curated")
async def models_curated() -> dict[str, Any]:
    return {"models": await run_in_threadpool(registry.curated_models)}


@app.get("/models/loaded")
async def models_loaded() -> dict[str, Any]:
    """Model ids currently held in memory, least- to most-recently used."""
    return {"models": list(_engines().loaded_model_ids())}


@app.get("/models/catalog")
async def models_catalog(
    task: str = "tts",
    search: str | None = None,
    limit: int = 50,
    supported_only: bool = False,
    sort: str = "downloads",
    cursor: str | None = None,
) -> dict[str, Any]:
    if task not in ("tts", "stt"):
        raise HTTPException(400, "task must be 'tts' or 'stt'.")
    if sort not in ("downloads", "likes", "trending"):
        raise HTTPException(400, "sort must be 'downloads', 'likes' or 'trending'.")
    try:
        return await run_in_threadpool(
            registry.catalog, task=task, search=search, limit=limit, supported_only=supported_only,
            sort=sort, cursor=cursor,
        )
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc


@app.post("/models/download")
async def models_download(body: dict[str, Any]) -> dict[str, Any]:
    model_id = body.get("model_id") if isinstance(body, dict) else None
    if not isinstance(model_id, str) or not model_id.strip():
        raise HTTPException(422, "model_id is required.")
    try:
        job = downloads.start(model_id.strip())
    except DownloadError as exc:
        raise HTTPException(exc.status_code, str(exc)) from exc
    return {"job": job}


@app.get("/downloads")
async def list_downloads() -> dict[str, Any]:
    return {"jobs": downloads.list_jobs()}


@app.get("/downloads/{job_id}")
async def get_download(job_id: str) -> dict[str, Any]:
    job = downloads.get_job(job_id)
    if job is None:
        raise HTTPException(404, "Download job not found.")
    return {"job": job}


@app.delete("/downloads/{job_id}")
async def cancel_download(job_id: str) -> dict[str, Any]:
    job = await run_in_threadpool(downloads.cancel, job_id)
    if job is None:
        raise HTTPException(404, "Download job not found.")
    return {"job": job}


@app.get("/storage")
async def storage() -> dict[str, Any]:
    def compute() -> dict[str, Any]:
        cache_dir = config.hf_hub_cache()
        models = [{"id": m["id"], "size_bytes": m["size_bytes"]} for m in registry.installed_models()]
        try:
            free = shutil.disk_usage(cache_dir if cache_dir.exists() else config.app_support_dir()).free
        except OSError:
            free = None
        return {
            "total_bytes": registry.cache_total_bytes(),
            "cache_dir": str(cache_dir),
            "models": models,
            "disk_free_bytes": free,
        }

    return await run_in_threadpool(compute)


# Path routes with {model_id:path} come after fixed routes so they don't shadow them.

@app.get("/models/{model_id:path}/voices")
async def model_voices(model_id: str) -> dict[str, Any]:
    model = await run_in_threadpool(_require_model, model_id, allow_network=False)
    if not model.get("supported"):
        return {"voices": [], "default": None}
    try:
        voices, default = await run_in_threadpool(_engines().list_voices, model)
    except Exception as exc:  # noqa: BLE001
        log.warning("list_voices(%s) failed: %s", model_id, exc)
        raise HTTPException(500, f"Could not list voices: {exc}") from exc
    return {"voices": list(voices or []), "default": default}


def _resolve_params(model: dict[str, Any], raw: Any, voice: str | None, language: str | None) -> dict[str, Any]:
    """Validate request `params` against the model's capability schema (422 on bad input)."""
    try:
        return dict(_engines().validate_params(model, raw, voice, language) or {})
    except ParamError as exc:
        raise HTTPException(422, str(exc)) from exc


@app.get("/models/{model_id:path}/capabilities")
async def model_capabilities(model_id: str, voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    """Settings schema and samples for a model's engine.

    Cheap: no weights are loaded and torch is never imported. Works before a model is downloaded.
    """
    model = await run_in_threadpool(_require_model, model_id)
    name = model.get("name") or model_id
    if not model.get("supported") or not model.get("engine"):
        reason = model.get("unsupported_reason") or "VoiceBox can't run this model."
        raise HTTPException(422, f"{name} isn't supported: {reason}")
    try:
        return await run_in_threadpool(_engines().capabilities, model, voice, language)
    except ValueError as exc:
        raise HTTPException(422, f"{name} isn't supported: {exc}") from exc


@app.post("/models/{model_id:path}/load")
async def model_load(model_id: str) -> dict[str, Any]:
    """Load a downloaded model into memory so the first generation starts immediately."""
    model = await run_in_threadpool(_require_model, model_id, installed=True, allow_network=False)

    def work() -> float:
        _ensure_still_installed(model)
        started = time.perf_counter()
        _engines().get_engine(model)
        return time.perf_counter() - started

    try:
        elapsed = await _run_locked(model["id"], work)
    except HTTPException:
        raise
    except Exception as exc:  # noqa: BLE001
        log.exception("load failed")
        raise HTTPException(500, f"Couldn't load {model.get('name') or model_id}: {exc}") from exc
    return {"loaded": True, "model_id": model["id"], "load_seconds": round(elapsed, 3)}


@app.post("/models/{model_id:path}/unload")
async def model_unload(model_id: str) -> dict[str, Any]:
    await _run_locked(model_id, lambda: _engines().unload(model_id))
    return {"unloaded": True}


@app.delete("/models/{model_id:path}")
async def model_delete(model_id: str) -> dict[str, Any]:
    def work() -> int:
        try:
            _engines().unload(model_id)
        except Exception as exc:  # noqa: BLE001 - deletion should still proceed
            log.warning("unload before delete failed: %s", exc)
        return downloads.delete(model_id)

    try:
        freed = await _run_locked(model_id, work)
    except DownloadError as exc:
        raise HTTPException(exc.status_code, str(exc)) from exc
    return {"deleted": True, "freed_bytes": freed}


def _ensure_still_installed(model: dict[str, Any]) -> None:
    """Re-check under the model lock: a DELETE may have run while this request waited.
    Loading a deleted model would silently re-download it outside the download manager."""
    if not registry.is_installed(model["id"]):
        raise HTTPException(409, f"'{model.get('name') or model['id']}' was removed. Download it again from Models.")


# --------------------------------------------------------------------------- text to speech

class TTSRequest(BaseModel):
    model_id: str
    text: str
    voice: str | None = None
    speed: float = Field(1.0, ge=0.25, le=4.0)
    language: str | None = None
    # Engine settings from GET /models/{id}/capabilities, validated in the handler so errors
    # read in plain language. `params.speed` wins over the top-level `speed`.
    params: Any = None


_CLOSERS = "\"'”’»)\\]」』"
# A sentence: text up to terminal punctuation (keeping trailing quotes/brackets) followed
# by whitespace, or up to a CJK full stop (no space needed), or to the end of the text.
_SENTENCE = re.compile(
    rf"\S.*?(?:[.!?;:…][{_CLOSERS}]*(?=\s|$)|[。！？][{_CLOSERS}]*|$)", re.S
)


def chunk_text(text: str, max_chars: int = CHUNK_CHARS) -> list[str]:
    """Split text into sentence-aligned chunks of at most ~max_chars characters."""
    text = re.sub(r"[ \t\r\f\v]+", " ", text).strip()
    if not text:
        return []
    sentences: list[str] = []
    for para in re.split(r"\n\s*\n", text):
        para = para.replace("\n", " ").strip()
        if not para:
            continue
        sentences.extend(m.group().strip() for m in _SENTENCE.finditer(para) if m.group().strip())

    pieces: list[str] = []
    for sentence in sentences:
        if len(sentence) <= max_chars:
            pieces.append(sentence)
            continue
        # Long sentence: break at commas, then at word boundaries.
        buf = ""
        for part in re.split(r"(?<=[,，、])\s*", sentence):
            while len(part) > max_chars:
                cut = part.rfind(" ", 0, max_chars)
                cut = cut if cut > max_chars // 3 else max_chars
                head, part = part[:cut].strip(), part[cut:].strip()
                if buf:
                    pieces.append(buf)
                    buf = ""
                pieces.append(head)
            if buf and len(buf) + 1 + len(part) > max_chars:
                pieces.append(buf)
                buf = part
            else:
                buf = f"{buf} {part}".strip()
        if buf:
            pieces.append(buf)

    # Merge short neighbours so the engine gets natural, reasonably sized inputs.
    chunks: list[str] = []
    for piece in pieces:
        if chunks and len(chunks[-1]) + 1 + len(piece) <= max_chars:
            chunks[-1] = f"{chunks[-1]} {piece}"
        else:
            chunks.append(piece)
    return chunks


def encode_wav(audio: np.ndarray, sample_rate: int) -> bytes:
    import soundfile as sf

    buf = io.BytesIO()
    sf.write(buf, np.clip(audio, -1.0, 1.0), sample_rate, format="WAV", subtype="PCM_16")
    return buf.getvalue()


def _resample(audio: np.ndarray, orig_sr: int, target_sr: int) -> np.ndarray:
    if orig_sr == target_sr or audio.size == 0:
        return audio
    try:
        import librosa

        return librosa.resample(audio, orig_sr=orig_sr, target_sr=target_sr).astype(np.float32)
    except Exception:  # noqa: BLE001 - fall back to scipy polyphase
        from math import gcd

        from scipy.signal import resample_poly

        g = gcd(orig_sr, target_sr)
        return resample_poly(audio, target_sr // g, orig_sr // g).astype(np.float32)


def _to_mono(audio: Any) -> np.ndarray:
    if hasattr(audio, "detach"):
        audio = audio.detach().cpu().float().numpy()
    arr = np.asarray(audio, dtype=np.float32)
    arr = np.squeeze(arr)
    if arr.ndim > 1:
        axis = 0 if arr.shape[0] < arr.shape[-1] else -1
        arr = arr.mean(axis=axis)
    return np.nan_to_num(arr.reshape(-1)).astype(np.float32, copy=False)


def _accepts(fn: Any, name: str) -> bool:
    try:
        return name in inspect.signature(fn).parameters
    except (TypeError, ValueError):
        return False


def synthesize_text(engine: Any, req: TTSRequest, params: dict[str, Any] | None = None) -> tuple[np.ndarray, int]:
    params = dict(params or {})
    speed = float(params.pop("speed", req.speed))
    extra = {"params": params} if _accepts(engine.synthesize, "params") else {}
    chunks = chunk_text(req.text)
    parts: list[np.ndarray] = []
    sample_rate: int | None = None
    for chunk in chunks:
        audio, sr = engine.synthesize(chunk, voice=req.voice, speed=speed, language=req.language, **extra)
        audio = _to_mono(audio)
        if sample_rate is None:
            sample_rate = int(sr)
        elif int(sr) != sample_rate:
            audio = _resample(audio, int(sr), sample_rate)
        if parts and audio.size:
            parts.append(np.zeros(int(sample_rate * CHUNK_PAUSE_SECONDS), dtype=np.float32))
        parts.append(audio)
    if sample_rate is None:
        raise HTTPException(400, "Text is empty.")
    audio = np.concatenate(parts) if parts else np.zeros(0, dtype=np.float32)
    if not np.any(audio):
        # e.g. emoji only, or a script this voice can't pronounce (MMS models are per-language).
        raise HTTPException(400, "The model produced no audio for this text. Check that the text is in a "
                                 "language and script this model supports.")
    peak = float(np.max(np.abs(audio))) if audio.size else 0.0
    if peak > 1.0:
        audio = audio / peak
    return audio.astype(np.float32, copy=False), sample_rate


@app.post("/tts")
async def tts(req: TTSRequest) -> Response:
    text = req.text.strip()
    if not text:
        raise HTTPException(400, "Text is empty.")
    if len(text) > MAX_TTS_CHARS:
        raise HTTPException(413, f"Text is too long (max {MAX_TTS_CHARS:,} characters).")
    model = await run_in_threadpool(_require_model, req.model_id, installed=True, allow_network=False)
    if model.get("task") != "tts":
        raise HTTPException(400, f"'{model['name']}' is not a text-to-speech model.")
    params = await run_in_threadpool(_resolve_params, model, req.params, req.voice, req.language)

    def work() -> tuple[bytes, int, float, float]:
        _ensure_still_installed(model)
        started = time.perf_counter()
        engine = _engines().get_engine(model)
        audio, sr = synthesize_text(engine, req, params)
        elapsed = time.perf_counter() - started
        return encode_wav(audio, sr), sr, audio.size / sr if sr else 0.0, elapsed

    try:
        wav, sr, duration, elapsed = await _run_locked(model["id"], work)
    except HTTPException:
        raise
    except Exception as exc:  # noqa: BLE001
        log.exception("tts failed")
        raise HTTPException(500, f"Speech generation failed: {exc}") from exc
    return Response(
        content=wav,
        media_type="audio/wav",
        headers={
            "X-Sample-Rate": str(sr),
            "X-Duration-Seconds": f"{duration:.3f}",
            "X-Generation-Seconds": f"{elapsed:.3f}",
        },
    )


# --------------------------------------------------------------------------- speech to text

def _convert_with_tool(src: str) -> tuple[np.ndarray, int] | None:
    """Decode with macOS `afconvert` (always present; handles m4a/aac/alac/caf/mp3) or
    `ffmpeg` if installed. libsndfile can't read MP4 containers and librosa no longer
    falls back to audioread."""
    import subprocess

    import soundfile as sf

    out = src + ".decoded.wav"
    commands = []
    if os.path.exists("/usr/bin/afconvert"):
        commands.append(["/usr/bin/afconvert", "-f", "WAVE", "-d", f"LEF32@{STT_SAMPLE_RATE}", "-c", "1", src, out])
    ffmpeg = shutil.which("ffmpeg") or next(
        (p for p in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg") if os.path.exists(p)), None)
    if ffmpeg:
        commands.append([ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", src,
                         "-ac", "1", "-ar", str(STT_SAMPLE_RATE), "-f", "wav", out])
    try:
        for cmd in commands:
            try:
                subprocess.run(cmd, check=True, capture_output=True, timeout=300)
                return sf.read(out, dtype="float32", always_2d=False)
            except Exception as exc:  # noqa: BLE001 - try the next tool
                log.info("%s could not decode audio: %s", os.path.basename(cmd[0]), exc)
        return None
    finally:
        if os.path.exists(out):
            os.unlink(out)


def decode_audio(data: bytes, filename: str | None = None) -> np.ndarray:
    """Decode audio bytes to float32 mono at 16 kHz."""
    import soundfile as sf

    try:
        audio, sr = sf.read(io.BytesIO(data), dtype="float32", always_2d=False)
    except Exception:  # noqa: BLE001 - formats libsndfile can't read (m4a, some mp3)
        suffix = os.path.splitext(filename or "")[1] or ".audio"
        with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as tmp:
            tmp.write(data)
            path = tmp.name
        try:
            decoded = _convert_with_tool(path)
            if decoded is None:
                raise HTTPException(
                    415, "Could not decode the audio file. Try WAV, FLAC, MP3 or M4A."
                )
            audio, sr = decoded
        finally:
            os.unlink(path)
    audio = _to_mono(audio)
    return _resample(audio, int(sr), STT_SAMPLE_RATE)


def _call_transcribe(engine: Any, audio: np.ndarray, language: str | None, timestamps: bool, task: str,
                     params: dict[str, Any] | None = None) -> dict:
    kwargs: dict[str, Any] = {"language": language, "timestamps": timestamps, "task": task}
    try:
        accepted = inspect.signature(engine.transcribe).parameters
    except (TypeError, ValueError):
        accepted = {}
    if "sample_rate" in accepted:
        kwargs["sample_rate"] = STT_SAMPLE_RATE
    if "params" in accepted:
        kwargs["params"] = dict(params or {})
    return engine.transcribe(audio, **kwargs)


def _truthy(value: str | None) -> bool:
    return str(value or "").strip().lower() in {"1", "true", "yes", "on"}


@app.post("/stt")
async def stt(
    file: UploadFile = File(...),
    model_id: str = Form(...),
    language: str | None = Form(None),
    timestamps: str | None = Form(None),
    task: str | None = Form(None),
    params: str | None = Form(None),
) -> dict[str, Any]:
    task = (task or "transcribe").strip().lower()
    if task not in ("transcribe", "translate"):
        raise HTTPException(400, "task must be 'transcribe' or 'translate'.")
    language = (language or "").strip() or None
    if language and language.lower() in {"auto", "detect"}:
        language = None
    model = await run_in_threadpool(_require_model, model_id, installed=True, allow_network=False)
    if model.get("task") != "stt":
        raise HTTPException(400, f"'{model['name']}' is not a speech-to-text model.")
    try:
        raw_params = parse_json_object(params)
    except ParamError as exc:
        raise HTTPException(422, str(exc)) from exc
    clean = await run_in_threadpool(_resolve_params, model, raw_params, None, language)
    data = await file.read()
    if not data:
        raise HTTPException(400, "The uploaded audio file is empty.")
    audio = await run_in_threadpool(decode_audio, data, file.filename)
    if audio.size == 0:
        raise HTTPException(400, "The audio contains no samples.")
    duration = audio.size / STT_SAMPLE_RATE
    want_ts = _truthy(timestamps)
    if "timestamps" in clean:  # params.timestamps ('none' | 'segment' | 'word') wins
        want_ts = clean["timestamps"] != "none"

    def work() -> tuple[dict, float]:
        _ensure_still_installed(model)
        started = time.perf_counter()
        engine = _engines().get_engine(model)
        result = _call_transcribe(engine, audio, language, want_ts, task, clean)
        return result, time.perf_counter() - started

    try:
        result, elapsed = await _run_locked(model["id"], work)
    except HTTPException:
        raise
    except Exception as exc:  # noqa: BLE001
        log.exception("stt failed")
        raise HTTPException(500, f"Transcription failed: {exc}") from exc
    segments = [
        {"start": float(s.get("start") or 0.0), "end": float(s.get("end") or 0.0), "text": str(s.get("text", "")).strip()}
        for s in (result.get("segments") or [])
    ]
    return {
        "text": str(result.get("text") or "").strip(),
        "language": result.get("language") or language,
        "duration_seconds": round(duration, 3),
        "generation_seconds": round(elapsed, 3),
        "segments": segments,
    }


# --------------------------------------------------------------------------- shutdown

_server: Any = None


@app.post("/shutdown")
async def shutdown() -> dict[str, Any]:
    def stop() -> None:
        if _server is not None:
            _server.should_exit = True
        else:  # not running under our uvicorn wrapper
            os.kill(os.getpid(), signal.SIGTERM)

    asyncio.get_running_loop().call_later(0.2, stop)
    return {"shutting_down": True}


# --------------------------------------------------------------------------- entry point

def _start_parent_watchdog() -> None:
    """Exit when the launching app dies (crash, force quit, SIGKILL) so no orphan keeps
    holding GPU memory. Enabled when the app passes VOICEBOX_PARENT_PID."""
    raw = os.environ.get("VOICEBOX_PARENT_PID", "").strip()
    if not raw.isdigit():
        return
    parent_pid = int(raw)

    def parent_alive() -> bool:
        if os.getppid() != parent_pid:
            return False
        try:
            os.kill(parent_pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        return True

    def watch() -> None:
        while True:
            time.sleep(1.0)
            if not parent_alive():
                log.warning("parent process %d is gone; shutting down", parent_pid)
                try:
                    downloads.cancel_all()
                except Exception:  # noqa: BLE001
                    pass
                if _server is not None:
                    _server.should_exit = True
                time.sleep(4.0)
                os._exit(0)

    threading.Thread(target=watch, name="parent-watchdog", daemon=True).start()


def main(argv: list[str] | None = None) -> None:
    global _server
    _start_parent_watchdog()
    _start_idle_unloader()
    parser = argparse.ArgumentParser(description="VoiceBox local inference server")
    parser.add_argument("--port", type=int, default=config.DEFAULT_PORT)
    parser.add_argument("--host", default=config.HOST)
    parser.add_argument("--log-level", default=os.environ.get("VOICEBOX_LOG_LEVEL", "info"))
    args = parser.parse_args(argv)
    service_lock = runtime.acquire_lock()
    if service_lock is None:
        print("VoiceBox local service is already running.", flush=True)
        return

    logging.basicConfig(
        level=getattr(logging, args.log_level.upper(), logging.INFO),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        stream=sys.stderr,
    )

    import uvicorn

    class _Server(uvicorn.Server):
        async def startup(self, sockets=None) -> None:
            await super().startup(sockets=sockets)
            if self.started:
                # torch is imported by the first model load, not here: a login service
                # that never loads a model stays at its idle footprint.
                port = args.port
                for server in getattr(self, "servers", []) or []:
                    for sock in getattr(server, "sockets", []) or []:
                        port = sock.getsockname()[1]
                        break
                runtime.publish(port)
                print(f"VOICEBOX_READY port={port}", flush=True)

    uv_config = uvicorn.Config(app, host=args.host, port=args.port, log_level=args.log_level.lower(),
                               access_log=False, timeout_graceful_shutdown=3)
    _server = _Server(uv_config)
    try:
        _server.run()
    finally:
        runtime.clear()
        service_lock.close()
    if not _server.started:
        sys.exit(1)


if __name__ == "__main__":
    main()
