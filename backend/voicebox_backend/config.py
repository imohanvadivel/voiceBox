"""Paths and runtime configuration for the VoiceBox backend.

All paths are resolved lazily from the environment so tests (and the app) can
override them via env vars before first use.
"""

from __future__ import annotations

import importlib.util
import os
import json
import platform
import sys
from functools import lru_cache
from pathlib import Path

APP_NAME = "VoiceBox"
DEFAULT_PORT = 47860
HOST = "127.0.0.1"

# Release a loaded model's memory after it has not been used for this long (seconds).
# Generous on purpose: the app reloads it transparently, but reloading costs a few seconds.
# Override with VOICEBOX_IDLE_UNLOAD_SECONDS; 0 disables idle unloading.
MODEL_IDLE_UNLOAD_SECONDS = 30 * 60


def idle_unload_seconds() -> float:
    raw = os.environ.get("VOICEBOX_IDLE_UNLOAD_SECONDS", "").strip()
    try:
        return max(0.0, float(raw)) if raw else float(MODEL_IDLE_UNLOAD_SECONDS)
    except ValueError:
        return float(MODEL_IDLE_UNLOAD_SECONDS)


def app_support_dir() -> Path:
    """`~/Library/Application Support/VoiceBox` (override with VOICEBOX_APP_SUPPORT)."""
    override = os.environ.get("VOICEBOX_APP_SUPPORT")
    path = Path(override).expanduser() if override else Path.home() / "Library" / "Application Support" / APP_NAME
    path.mkdir(parents=True, exist_ok=True)
    return path


def hf_home() -> Path:
    """HF_HOME used for all model weights (the app sets it to <appsupport>/hf-cache)."""
    value = os.environ.get("HF_HOME")
    path = Path(value).expanduser() if value else app_support_dir() / "hf-cache"
    return path


def hf_hub_cache() -> Path:
    """The hub cache directory (where `models--org--name` folders live)."""
    value = os.environ.get("HF_HUB_CACHE") or os.environ.get("HUGGINGFACE_HUB_CACHE")
    if value:
        return Path(value).expanduser()
    return hf_home() / "hub"


def models_metadata_path() -> Path:
    """JSON file storing metadata of downloaded models (for non-curated ones)."""
    return app_support_dir() / "models.json"


def ensure_env() -> None:
    """Make sure HF_HOME is set before huggingface_hub/transformers are imported."""
    if os.environ.get("VOICEBOX_BACKGROUND_SERVICE") == "1":
        # A login agent has no access to the GUI's process environment. Keep its
        # optional Hugging Face token in a user-only file, never in its launch plist.
        settings_path = app_support_dir() / "service-settings.json"
        if settings_path.exists():
            settings = json.loads(settings_path.read_text())
            token = settings.get("hf_token")
            if token:
                os.environ["HF_TOKEN"] = token
            else:
                os.environ.pop("HF_TOKEN", None)
    if not os.environ.get("HF_HOME"):
        os.environ["HF_HOME"] = str(app_support_dir() / "hf-cache")
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")
    os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")
    hf_hub_cache().mkdir(parents=True, exist_ok=True)


@lru_cache(maxsize=1)
def device() -> str:
    """`mps` when available, else `cpu`. Override with VOICEBOX_DEVICE."""
    override = os.environ.get("VOICEBOX_DEVICE")
    if override:
        return override
    try:
        import torch

        if torch.backends.mps.is_available():
            return "mps"
    except Exception:  # noqa: BLE001 - torch missing or broken: cpu is the safe answer
        pass
    return "cpu"


def reported_device() -> str:
    """The device for /health without importing torch (~160 MB), so an idle service stays light.

    The real probe once a model load ran it; before that, Apple silicon means `mps` (the torch
    builds VoiceBox installs, >= 2.3, are arm64-only on macOS and ship MPS).
    """
    override = os.environ.get("VOICEBOX_DEVICE")
    if override:
        return override
    if device.cache_info().currsize:
        return device()
    if sys.platform == "darwin" and platform.machine() == "arm64" and importlib.util.find_spec("torch"):
        return "mps"
    return "cpu"
