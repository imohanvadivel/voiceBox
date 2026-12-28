"""Engine protocols and shared helpers (device selection, audio normalisation)."""

from __future__ import annotations

import logging
import threading
from abc import ABC, abstractmethod
from typing import Any, Callable, TypeVar

import numpy as np

log = logging.getLogger("voicebox.engines")

T = TypeVar("T")

# Metal (MPS) command buffers are not safe to encode from several threads at once:
# running two models concurrently aborts the whole process with
# "A command encoder is already encoding to this command buffer". Every load, forward
# pass and cache flush therefore runs under this process-wide lock.
# Lock order: engine._lock -> DEVICE_LOCK.
DEVICE_LOCK = threading.RLock()

VoiceInfo = dict[str, Any]  # {"id", "name", "language", "gender"}
Transcription = dict[str, Any]  # {"text", "language", "segments": [{"start","end","text"}]}


# --------------------------------------------------------------------------- device


def preferred_device() -> str:
    """`mps` when available, else `cpu` (honours VOICEBOX_DEVICE via config)."""
    try:
        from .. import config

        return config.device()
    except Exception:  # noqa: BLE001 - config unavailable: probe torch directly
        try:
            import torch

            return "mps" if torch.backends.mps.is_available() else "cpu"
        except Exception:  # noqa: BLE001
            return "cpu"


def free_device_memory() -> None:
    """Release cached accelerator memory after a model is dropped."""
    import gc

    gc.collect()
    try:
        import torch

        if torch.backends.mps.is_available():
            with DEVICE_LOCK:
                torch.mps.empty_cache()
        if torch.cuda.is_available():
            torch.cuda.empty_cache()
    except Exception:  # noqa: BLE001 - best effort
        pass


def is_device_error(exc: BaseException) -> bool:
    """Heuristic: does this exception look like an MPS/accelerator incompatibility?"""
    msg = f"{type(exc).__name__}: {exc}".lower()
    keywords = ("mps", "metal", "not implemented for", "notimplementederror", "placeholder storage",
                "unsupported", "out of memory", "device")
    return isinstance(exc, NotImplementedError) or any(k in msg for k in keywords)


# --------------------------------------------------------------------------- audio


def to_mono_float32(audio: Any) -> np.ndarray:
    """Convert a tensor/array of any shape to a 1-D float32 array clipped to [-1, 1]."""
    if hasattr(audio, "detach"):
        audio = audio.detach().to("cpu").float().numpy()
    arr = np.asarray(audio, dtype=np.float32)
    arr = np.squeeze(arr)
    if arr.ndim > 1:
        # (channels, samples) or (samples, channels): average along the smaller axis.
        axis = 0 if arr.shape[0] < arr.shape[-1] else -1
        arr = arr.mean(axis=axis)
    arr = np.nan_to_num(arr.reshape(-1), nan=0.0, posinf=0.0, neginf=0.0)
    peak = float(np.max(np.abs(arr))) if arr.size else 0.0
    if peak > 1.0:
        arr = arr / peak
    return np.clip(arr, -1.0, 1.0).astype(np.float32, copy=False)


def apply_speed(audio: np.ndarray, speed: float | None) -> np.ndarray:
    """Pitch-preserving time stretch for engines without native speed control."""
    if not speed or abs(float(speed) - 1.0) < 1e-3 or audio.size < 2048:
        return audio
    speed = float(min(max(speed, 0.25), 4.0))
    try:
        return _stretch(audio, speed)
    except Exception as exc:  # noqa: BLE001 - never fail synthesis because of speed
        log.warning("time stretch failed (%s); returning unmodified audio", exc)
        return audio


def _stretch(audio: np.ndarray, speed: float) -> np.ndarray:
    """Phase vocoder for mono speech. Engines call this on individual synthesis chunks."""
    import torch

    n_fft, hop = 2048, 512
    window = torch.hann_window(n_fft)
    spectrum = torch.stft(torch.as_tensor(audio, dtype=torch.float32), n_fft, hop,
                          window=window, pad_mode="constant", return_complex=True)
    # Interpolate magnitudes at the requested rate. Advance phase by *one* synthesis
    # hop at each step so changing the duration does not shift the pitch.
    steps = torch.arange(0, spectrum.size(1), speed, dtype=torch.float64)
    # A fractional step (e.g. 1.15 across 69 frames) can include the end point.
    steps = steps[steps < spectrum.size(1)]
    indices = steps.long()
    padded = torch.nn.functional.pad(spectrum, (0, 1))
    left, right = padded[:, indices], padded[:, indices + 1]
    magnitude = torch.lerp(left.abs(), right.abs(), (steps - indices).float())
    expected = torch.arange(spectrum.size(0), dtype=torch.float64)[:, None] * (2 * np.pi * hop / n_fft)
    deviation = (right.angle() - left.angle()) - expected
    advance = expected + (deviation + np.pi).remainder(2 * np.pi) - np.pi
    phase = torch.cat((spectrum[:, :1].angle(), advance[:, :-1]), dim=1).cumsum(dim=1)
    stretched = torch.polar(magnitude, phase.remainder(2 * np.pi).float())
    return torch.istft(stretched, n_fft, hop, window=window, length=round(audio.size / speed)).numpy()


# --------------------------------------------------------------------------- base classes


class Engine(ABC):
    """Common base for loaded engines."""

    task: str = ""

    def __init__(self, model: dict[str, Any]):
        self.model_info = dict(model)
        self.model_id: str = model["id"]
        self.device: str = preferred_device()
        # A single model instance is not safe for concurrent forward passes.
        self._lock = threading.RLock()
        self._evicted = False  # set by the engine cache after unload()

    @abstractmethod
    def load(self) -> None:
        """Load weights onto `self.device` (called once by the engine cache)."""

    def unload(self) -> None:
        """Drop references to weights. Subclasses extend to clear their attributes."""
        for attr in list(vars(self)):
            if attr not in {"model_info", "model_id", "device", "_lock", "_evicted"}:
                setattr(self, attr, None)
        free_device_memory()

    def _move_to_cpu(self) -> None:
        """Reload on CPU after an accelerator failure."""
        log.warning("%s: falling back to cpu", self.model_id)
        self.unload()
        self.device = "cpu"
        self.load()

    def _run_with_fallback(self, fn: Callable[[], T]) -> T:
        """Run `fn`; on an accelerator error, move to CPU and retry once."""
        with self._lock, DEVICE_LOCK:
            if self._evicted:
                log.info("%s was evicted while a request held it; reloading", self.model_id)
                self.load()
                self._evicted = False
            try:
                return fn()
            except Exception as exc:
                if self.device == "cpu" or not is_device_error(exc):
                    raise
                log.warning("%s failed on %s: %s", self.model_id, self.device, exc)
                self._move_to_cpu()
                return fn()


class TTSEngine(Engine):
    task = "tts"
    sample_rate: int = 24000

    @abstractmethod
    def synthesize(
        self,
        text: str,
        voice: str | None = None,
        speed: float = 1.0,
        language: str | None = None,
        params: dict[str, Any] | None = None,
    ) -> tuple[np.ndarray, int]:
        """Return (mono float32 audio in [-1, 1], sample_rate).

        `params` holds validated engine settings from the capability schema (speed excluded).
        """

    def voices(self) -> list[VoiceInfo]:
        return []

    def default_voice(self) -> str | None:
        v = self.voices()
        return v[0]["id"] if v else None


class STTEngine(Engine):
    task = "stt"
    sample_rate: int = 16000

    @abstractmethod
    def transcribe(
        self,
        audio: np.ndarray,
        sample_rate: int,
        language: str | None = None,
        timestamps: bool | str = False,
        task: str = "transcribe",
        params: dict[str, Any] | None = None,
    ) -> Transcription:
        """Return {"text", "language", "segments": [{"start","end","text"}]}.

        `timestamps` is a bool or 'none' | 'segment' | 'word'; `params` holds validated
        engine settings from the capability schema (`params["timestamps"]` wins).
        """


def resample(audio: np.ndarray, orig_sr: int, target_sr: int) -> np.ndarray:
    audio = to_mono_float32(audio)
    if orig_sr == target_sr or audio.size == 0:
        return audio
    import soxr

    return soxr.resample(audio, orig_sr, target_sr, quality="HQ")


def dtype_kwargs() -> dict[str, Any]:
    """float32 dtype kwarg for `from_pretrained`/`pipeline` (`dtype` since transformers 4.56)."""
    import torch
    import transformers

    major, minor = (int(x) for x in transformers.__version__.split(".")[:2])
    return {"dtype": torch.float32} if (major, minor) >= (4, 56) else {"torch_dtype": torch.float32}
