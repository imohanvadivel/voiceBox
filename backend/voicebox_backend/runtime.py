"""Discovery and single-instance ownership for the local service.

Both app-owned and login services hold the same advisory lock for their lifetime.
The instance id in /health lets the app verify a discovered port before using it.
"""

from __future__ import annotations

import fcntl
import json
import os
import tempfile
import uuid
from pathlib import Path
from typing import IO

from . import config

INSTANCE_ID = uuid.uuid4().hex


def acquire_lock() -> IO[str] | None:
    handle = (config.app_support_dir() / "service.lock").open("a")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        return None
    return handle


def publish(port: int) -> None:
    directory = config.app_support_dir()
    data = {"port": port, "pid": os.getpid(), "instance_id": INSTANCE_ID,
            "background": os.environ.get("VOICEBOX_BACKGROUND_SERVICE") == "1"}
    with tempfile.NamedTemporaryFile(mode="w", dir=directory, delete=False) as handle:
        try:
            json.dump(data, handle)
            handle.close()
            os.replace(handle.name, directory / "service.json")
        finally:
            Path(handle.name).unlink(missing_ok=True)


def clear() -> None:
    path = config.app_support_dir() / "service.json"
    try:
        if json.loads(path.read_text()).get("instance_id") == INSTANCE_ID:
            path.unlink(missing_ok=True)
    except (OSError, ValueError):
        pass
