"""Service ownership and login-launcher integration, with isolated storage and no models."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

import pytest

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))

from voicebox_backend import config, runtime  # noqa: E402


@pytest.fixture()
def support(tmp_path, monkeypatch):
    monkeypatch.setenv("VOICEBOX_APP_SUPPORT", str(tmp_path))
    monkeypatch.setenv("HF_HOME", str(tmp_path / "hf-cache"))
    monkeypatch.setenv("PYTHONPATH", str(BACKEND))
    monkeypatch.setenv("HF_HUB_OFFLINE", "1")
    return tmp_path


def test_only_one_process_can_own_service(support):
    handle = runtime.acquire_lock()
    assert handle is not None
    code = "from voicebox_backend import runtime; h = runtime.acquire_lock(); print(h is not None)"
    try:
        result = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True)
        assert result.stdout.strip() == "False"
    finally:
        handle.close()
    result = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True)
    assert result.stdout.strip() == "True"


def test_discovery_cleanup_only_removes_own_instance(support, monkeypatch):
    monkeypatch.setenv("VOICEBOX_BACKGROUND_SERVICE", "1")
    runtime.publish(47860)
    path = support / "service.json"
    record = json.loads(path.read_text())
    assert record == {"port": 47860, "pid": os.getpid(), "instance_id": runtime.INSTANCE_ID, "background": True}
    assert path.stat().st_mode & 0o777 == 0o600
    record["instance_id"] = "another-service"
    path.write_text(json.dumps(record))
    runtime.clear()
    assert path.exists()
    runtime.publish(47861)
    runtime.clear()
    assert not path.exists()


def test_login_service_configuration(support, monkeypatch):
    monkeypatch.setenv("VOICEBOX_BACKGROUND_SERVICE", "1")
    monkeypatch.setenv("HF_TOKEN", "old-test-token")
    path = support / "service-settings.json"
    path.write_text(json.dumps({"hf_token": "new-test-token"}))
    config.ensure_env()
    assert os.environ["HF_TOKEN"] == "new-test-token"
    path.write_text(json.dumps({"hf_token": None}))
    config.ensure_env()
    assert "HF_TOKEN" not in os.environ


@pytest.mark.parametrize("launcher_kind", ["script", "native"])
def test_login_launcher_discovery_duplicate_restart_and_shutdown(support, monkeypatch, launcher_kind):
    # Use the real bundled launcher and backend; the private environment wrapper
    # points at the interpreter running pytest, without installing anything.
    resources = support / "Resources"
    resources.mkdir()
    shutil.copy(BACKEND.parent / "Resources" / "run_service.sh", resources)
    (resources / "backend").symlink_to(BACKEND, target_is_directory=True)
    if launcher_kind == "native":
        native_source = BACKEND.parent / "build/VoiceBox.app/Contents/MacOS/VoiceBoxService"
        if not native_source.exists():
            pytest.skip("Build the signed helper with make app to test its entry point")
        native = support / "MacOS" / "VoiceBoxService"
        native.parent.mkdir()
        shutil.copy(native_source, native)
        command = [str(native)]
    else:
        command = ["/bin/bash", str(resources / "run_service.sh")]
    python = support / "venv" / "bin" / "python"
    python.parent.mkdir(parents=True)
    python.symlink_to(sys.executable)
    # Preserve the existing venv's prefix when the Python executable is symlinked.
    venv_config = Path(sys.prefix) / "pyvenv.cfg"
    if venv_config.exists():
        shutil.copy(venv_config, python.parents[1] / "pyvenv.cfg")
        (python.parents[1] / "lib").symlink_to(Path(sys.prefix) / "lib", target_is_directory=True)
    monkeypatch.setenv("VOICEBOX_PARENT_PID", "99999999")  # the launcher must clear this
    monkeypatch.setenv("VOICEBOX_DEVICE", "cpu")

    def health(port):
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=3) as response:
            return json.load(response)

    def wait_ready(process):
        deadline = time.monotonic() + 45
        while time.monotonic() < deadline:
            if process.poll() is not None:
                pytest.fail("Login launcher exited before readiness: " + (support / "backend.log").read_text()[-2000:])
            try:
                record = json.loads((support / "service.json").read_text())
                info = health(record["port"])
                if info["instance_id"] == record["instance_id"]:
                    return record, info
            except (OSError, ValueError):
                time.sleep(0.1)
        pytest.fail("Login launcher didn't become ready")

    last_instance = None
    for attempt in range(2):
        process = subprocess.Popen(command)
        try:
            record, info = wait_ready(process)
            assert record["background"] and info["background"]
            assert info["torch"] and info["device"] == "cpu"
            assert record["pid"] == process.pid
            assert record["instance_id"] != last_instance
            last_instance = record["instance_id"]
            # Independent clients reconnect to the same process without loading models.
            assert health(record["port"])["instance_id"] == last_instance
            if attempt == 0:
                duplicate = subprocess.run([sys.executable, "-m", "voicebox_backend.server", "--port", "0"],
                                           capture_output=True, text=True, timeout=15)
                assert duplicate.returncode == 0
                assert "already running" in duplicate.stdout
                assert json.loads((support / "service.json").read_text())["pid"] == process.pid
            request = urllib.request.Request(f"http://127.0.0.1:{record['port']}/shutdown", method="POST")
            with urllib.request.urlopen(request, timeout=3) as response:
                assert json.load(response)["shutting_down"]
            assert process.wait(timeout=10) == 0
            assert not (support / "service.json").exists()
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def test_health_reports_torch_and_device_without_importing_torch(support, monkeypatch):
    """An idle (login-started) service must not pay torch's ~160 MB until a model loads."""
    monkeypatch.delenv("VOICEBOX_DEVICE", raising=False)
    script = """
import json, sys
from importlib.metadata import version
from fastapi.testclient import TestClient
from voicebox_backend import config, server
with TestClient(server.app) as client:
    info = client.get("/health").json()
assert "torch" not in sys.modules, "/health imported torch"
assert info["torch"] == version("torch").split("+")[0], info
probed = config.device()  # what a model load uses
with TestClient(server.app) as client:
    assert client.get("/health").json()["device"] == probed
assert info["device"] == probed, (info["device"], probed)
"""
    result = subprocess.run([sys.executable, "-c", script], cwd=BACKEND, capture_output=True, text=True, timeout=60)
    assert result.returncode == 0, result.stderr[-2000:]
