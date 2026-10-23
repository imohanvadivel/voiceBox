"""API smoke tests. Engines are stubbed, the HF cache is a temp dir, and no network is used."""

from __future__ import annotations

import io
import os
import sys
import time
import types
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf

BACKEND_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND_DIR))


# --------------------------------------------------------------------------- fixtures

class FakeTTS:
    sample_rate = 22050

    def __init__(self, model):
        self.model = model
        self.calls: list[str] = []

    def synthesize(self, text, voice=None, speed=1.0, language=None):
        self.calls.append(text)
        n = int(self.sample_rate * 0.1)
        t = np.arange(n, dtype=np.float32) / self.sample_rate
        return (0.3 * np.sin(2 * np.pi * 440 * t)).astype(np.float32), self.sample_rate

    def voices(self):
        return [{"id": "v1", "name": "One", "language": "en-us", "gender": "female"}], "v1"


class FakeSTT:
    def __init__(self, model):
        self.model = model
        self.last_audio = None

    def transcribe(self, audio, language=None, timestamps=False, task="transcribe"):
        self.last_audio = audio
        segs = [{"start": 0.0, "end": 0.5, "text": " hello "}] if timestamps else []
        return {"text": " hello world ", "language": language or "en", "segments": segs}


@pytest.fixture()
def env(tmp_path, monkeypatch):
    support = tmp_path / "support"
    monkeypatch.setenv("VOICEBOX_APP_SUPPORT", str(support))
    monkeypatch.setenv("HF_HOME", str(support / "hf-cache"))
    monkeypatch.delenv("HF_HUB_CACHE", raising=False)
    monkeypatch.delenv("HUGGINGFACE_HUB_CACHE", raising=False)
    monkeypatch.setenv("HF_HUB_OFFLINE", "1")
    monkeypatch.setenv("VOICEBOX_DEVICE", "cpu")

    engines = types.ModuleType("voicebox_backend.engines")
    engines.loaded = {}
    engines.unloaded = []

    def get_engine(model):
        if model["id"] not in engines.loaded:
            engines.loaded[model["id"]] = (FakeTTS if model["task"] == "tts" else FakeSTT)(model)
        return engines.loaded[model["id"]]

    def unload(model_id):
        engines.unloaded.append(model_id)
        engines.loaded.pop(model_id, None)

    def unload_all():
        engines.loaded.clear()

    def list_voices(model):
        if model.get("engine") == "kokoro":
            return FakeTTS(model).voices()
        return [], None

    engines.get_engine = get_engine
    engines.unload = unload
    engines.unload_all = unload_all
    engines.list_voices = list_voices

    from voicebox_backend import config, registry, server

    monkeypatch.setitem(sys.modules, "voicebox_backend.engines", engines)
    monkeypatch.setattr(server, "_engines", lambda: engines)
    config.device.cache_clear()

    def offline(*a, **k):
        raise ConnectionError("offline")

    monkeypatch.setattr(registry, "_hub_api", lambda: types.SimpleNamespace(
        list_models=offline, model_info=offline))
    registry.clear_caches()
    config.ensure_env()
    yield types.SimpleNamespace(engines=engines, hub=config.hf_hub_cache(), support=support)
    registry.clear_caches()


@pytest.fixture()
def client(env):
    from fastapi.testclient import TestClient

    from voicebox_backend.server import app

    with TestClient(app) as c:
        yield c


def fake_install(hub: Path, repo_id: str, files: dict[str, bytes], repo_type: str = "model") -> None:
    """Create a minimal valid HF cache entry."""
    prefix = {"model": "models", "dataset": "datasets"}[repo_type]
    repo = hub / f"{prefix}--{repo_id.replace('/', '--')}"
    commit = "a" * 40
    (repo / "refs").mkdir(parents=True, exist_ok=True)
    (repo / "refs" / "main").write_text(commit)
    snap = repo / "snapshots" / commit
    (repo / "blobs").mkdir(parents=True, exist_ok=True)
    for i, (name, data) in enumerate(files.items()):
        blob = repo / "blobs" / f"{i:040x}"
        blob.write_bytes(data)
        target = snap / name
        target.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(os.path.relpath(blob, target.parent), target)


def wav_bytes(seconds=0.5, sr=44100, channels=2) -> bytes:
    n = int(seconds * sr)
    data = np.zeros((n, channels), dtype=np.float32)
    data[:, 0] = 0.2 * np.sin(np.linspace(0, 200, n))
    buf = io.BytesIO()
    sf.write(buf, data, sr, format="WAV")
    return buf.getvalue()


# --------------------------------------------------------------------------- tests

def test_health(client):
    r = client.get("/health")
    assert r.status_code == 200
    body = r.json()
    assert body["status"] == "ok" and body["version"] == "0.1.0" and body["device"] == "cpu"


def test_curated_and_installed_empty(client):
    curated = client.get("/models/curated").json()["models"]
    ids = [m["id"] for m in curated]
    assert ids[0] == "hexgrad/Kokoro-82M"
    assert "openai/whisper-small" in ids
    kokoro = curated[0]
    assert kokoro["recommended"] and kokoro["curated"] and kokoro["supported"] and kokoro["has_voices"]
    assert not kokoro["installed"]
    expected_keys = {"id", "name", "task", "engine", "supported", "unsupported_reason", "installed", "size_bytes",
                     "description", "languages", "downloads", "likes", "curated", "recommended", "has_voices"}
    assert all(set(m) >= expected_keys for m in curated)
    assert client.get("/models/installed").json() == {"models": []}


def test_installed_detection_hides_companions(client, env):
    fake_install(env.hub, "microsoft/speecht5_tts", {"config.json": b'{"model_type":"speecht5"}', "pytorch_model.bin": b"x" * 1000})
    fake_install(env.hub, "microsoft/speecht5_hifigan", {"config.json": b"{}", "pytorch_model.bin": b"y" * 500})
    fake_install(env.hub, "someone/custom-vits", {"config.json": b'{"model_type":"vits"}', "model.safetensors": b"z" * 10})
    models = {m["id"]: m for m in client.get("/models/installed").json()["models"]}
    assert set(models) == {"microsoft/speecht5_tts", "someone/custom-vits"}
    assert models["microsoft/speecht5_tts"]["size_bytes"] >= 1500  # includes vocoder companion
    assert models["someone/custom-vits"]["engine"] == "vits" and models["someone/custom-vits"]["supported"]
    curated = {m["id"]: m for m in client.get("/models/curated").json()["models"]}
    assert curated["microsoft/speecht5_tts"]["installed"]

    storage = client.get("/storage").json()
    assert storage["total_bytes"] >= 1510
    assert {m["id"] for m in storage["models"]} == set(models)
    assert storage["disk_free_bytes"] > 0


def test_catalog_offline_fallback(client, env):
    fake_install(env.hub, "someone/custom-vits", {"config.json": b'{"model_type":"vits"}', "model.safetensors": b"z"})
    body = client.get("/models/catalog", params={"task": "tts"}).json()
    assert body["offline"] is True
    ids = [m["id"] for m in body["models"]]
    assert "hexgrad/Kokoro-82M" in ids and "someone/custom-vits" in ids
    assert all(m["task"] == "tts" for m in body["models"])
    stt = client.get("/models/catalog", params={"task": "stt", "search": "tiny"}).json()["models"]
    assert [m["id"] for m in stt] == ["openai/whisper-tiny"]
    assert client.get("/models/catalog", params={"task": "nope"}).status_code == 400


def test_catalog_online_annotates(client, monkeypatch):
    from voicebox_backend import registry

    def info(id, library_name, tags, pipeline_tag="text-to-speech", gated=False):
        return types.SimpleNamespace(id=id, library_name=library_name, tags=tags, pipeline_tag=pipeline_tag,
                                     gated=gated, downloads=10, likes=2, safetensors=None, config=None)

    rows = [
        info("hexgrad/Kokoro-82M", None, ["text-to-speech"]),
        info("facebook/mms-tts-fra", "transformers", ["transformers", "vits", "fr"]),
        info("coqui/XTTS-v2", "coqui", ["coqui"]),
        info("org/some-tts", "transformers", ["transformers", "musicgen"]),
        info("org/parler", "transformers", ["transformers", "parler_tts"]),
        info("org/remote", "transformers", ["transformers", "vits", "custom_code"]),
        info("org/gguf-tts", None, ["gguf"]),
        info("microsoft/speecht5_hifigan", "transformers", ["transformers"]),
    ]
    monkeypatch.setattr(registry, "_hub_api", lambda: types.SimpleNamespace(list_models=lambda **k: iter(rows)))
    registry.clear_caches()
    models = {m["id"]: m for m in client.get("/models/catalog?task=tts&sort=trending").json()["models"]}
    assert "microsoft/speecht5_hifigan" not in models
    assert models["hexgrad/Kokoro-82M"]["engine"] == "kokoro" and models["hexgrad/Kokoro-82M"]["curated"]
    assert models["facebook/mms-tts-fra"]["engine"] == "vits" and models["facebook/mms-tts-fra"]["languages"] == ["fr"]
    assert not models["coqui/XTTS-v2"]["supported"] and "Coqui" in models["coqui/XTTS-v2"]["unsupported_reason"]
    assert models["org/some-tts"]["engine"] == "transformers-tts"
    assert not models["org/parler"]["supported"] and "parler_tts" not in str(models["org/parler"]["engine"])
    assert not models["org/remote"]["supported"]
    assert not models["org/gguf-tts"]["supported"]
    supported = client.get("/models/catalog?task=tts&supported_only=true").json()["models"]
    assert all(m["supported"] for m in supported)


def test_detect_support_rules():
    from voicebox_backend.registry import detect_support

    assert detect_support("openai/whisper-tiny", library_name="transformers",
                          pipeline_tag="automatic-speech-recognition", tags=["whisper"])["engine"] == "whisper"
    assert detect_support("facebook/wav2vec2-base-960h", library_name="transformers",
                          pipeline_tag="automatic-speech-recognition", tags=["wav2vec2"])["engine"] == "transformers-asr"
    assert detect_support("suno/bark", library_name="transformers", pipeline_tag="text-to-speech",
                          tags=["bark"])["engine"] == "bark"
    gated = detect_support("x/y", library_name="transformers", pipeline_tag="text-to-speech", gated="auto")
    assert not gated["supported"] and "Gated" in gated["unsupported_reason"]
    assert not detect_support("someone/kokoro-onnx", pipeline_tag="text-to-speech")["supported"]
    # Architectures the generic pipelines can't run must not be offered for download.
    qwen = detect_support("Qwen/Qwen3-ASR-0.6B-hf", library_name="transformers",
                          pipeline_tag="automatic-speech-recognition", model_type="qwen3_asr")
    assert not qwen["supported"] and "qwen3_asr" in qwen["unsupported_reason"]
    assert not detect_support("myshell-ai/MeloTTS-English", library_name="transformers",
                              pipeline_tag="text-to-speech", tags=["transformers"])["supported"]
    assert detect_support("x/w2v", library_name="transformers", pipeline_tag="automatic-speech-recognition",
                          model_type="wav2vec2")["engine"] == "transformers-asr"


def test_tts_requires_installed(client):
    r = client.post("/tts", json={"model_id": "hexgrad/Kokoro-82M", "text": "Hello"})
    assert r.status_code == 409
    assert "detail" in r.json()


def test_tts_generates_wav_with_chunking(client, env):
    fake_install(env.hub, "facebook/mms-tts-eng", {"config.json": b'{"model_type":"vits"}', "model.safetensors": b"w"})
    text = " ".join(f"This is sentence number {i}, which is reasonably long for testing." for i in range(30))
    r = client.post("/tts", json={"model_id": "facebook/mms-tts-eng", "text": text, "speed": 1.2})
    assert r.status_code == 200, r.text
    assert r.headers["content-type"] == "audio/wav"
    assert r.headers["x-sample-rate"] == "22050"
    audio, sr = sf.read(io.BytesIO(r.content))
    assert sr == 22050 and audio.ndim == 1
    engine = env.engines.loaded["facebook/mms-tts-eng"]
    assert len(engine.calls) > 1 and all(len(c) <= 400 for c in engine.calls)
    assert float(r.headers["x-duration-seconds"]) == pytest.approx(len(audio) / sr, abs=1e-3)
    assert client.post("/tts", json={"model_id": "facebook/mms-tts-eng", "text": "   "}).status_code == 400


def test_chunk_text():
    from voicebox_backend.server import chunk_text

    assert chunk_text("") == []
    assert chunk_text("Hi there. How are you?") == ["Hi there. How are you?"]
    chunks = chunk_text("A" * 1000)
    assert all(len(c) <= 400 for c in chunks) and "".join(chunks) == "A" * 1000
    many = chunk_text("One. Two! Three? " * 100, max_chars=50)
    assert all(len(c) <= 50 for c in many)


def test_stt(client, env):
    fake_install(env.hub, "openai/whisper-tiny", {"config.json": b'{"model_type":"whisper"}', "model.safetensors": b"m"})
    r = client.post(
        "/stt",
        files={"file": ("clip.wav", wav_bytes(), "audio/wav")},
        data={"model_id": "openai/whisper-tiny", "timestamps": "true", "language": "auto"},
    )
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["text"] == "hello world"
    assert body["language"] == "en"
    assert body["duration_seconds"] == pytest.approx(0.5, abs=0.01)
    assert body["segments"] == [{"start": 0.0, "end": 0.5, "text": "hello"}]
    audio = env.engines.loaded["openai/whisper-tiny"].last_audio
    assert audio.dtype == np.float32 and audio.ndim == 1 and audio.size == 8000

    bad = client.post("/stt", files={"file": ("x.wav", b"not audio", "audio/wav")},
                      data={"model_id": "openai/whisper-tiny"})
    assert bad.status_code == 415
    wrong = client.post("/stt", files={"file": ("clip.wav", wav_bytes(), "audio/wav")},
                        data={"model_id": "hexgrad/Kokoro-82M"})
    assert wrong.status_code == 409


def test_voices_and_unload(client, env):
    r = client.get("/models/hexgrad/Kokoro-82M/voices")
    assert r.status_code == 200
    assert r.json() == {"voices": [{"id": "v1", "name": "One", "language": "en-us", "gender": "female"}], "default": "v1"}
    assert client.get("/models/facebook/mms-tts-eng/voices").json() == {"voices": [], "default": None}
    assert client.post("/models/hexgrad/Kokoro-82M/unload").json() == {"unloaded": True}
    assert "hexgrad/Kokoro-82M" in env.engines.unloaded


def test_delete_model(client, env):
    fake_install(env.hub, "facebook/mms-tts-eng", {"config.json": b"{}", "model.safetensors": b"q" * 4096})
    r = client.delete("/models/facebook/mms-tts-eng")
    assert r.status_code == 200, r.text
    assert r.json()["deleted"] is True and r.json()["freed_bytes"] >= 4096
    assert "facebook/mms-tts-eng" in env.engines.unloaded
    assert client.get("/models/installed").json() == {"models": []}
    assert client.delete("/models/facebook/mms-tts-eng").status_code == 404


def test_select_files():
    from voicebox_backend.downloads import select_files

    whisper = ["config.json", "flax_model.msgpack", "model.safetensors", "pytorch_model.bin", "tf_model.h5",
               "tokenizer.json", "README.md", ".gitattributes", "onnx/encoder.onnx", "model.fp32.safetensors",
               "generation_config.json", "vocab.json"]
    assert select_files({"id": "openai/whisper-tiny", "engine": "whisper"}, whisper) == [
        "config.json", "generation_config.json", "model.safetensors", "tokenizer.json", "vocab.json"]
    bark = ["config.json", "pytorch_model.bin", "speaker_embeddings/v2/en_speaker_0_coarse_prompt.npy",
            "speaker_embeddings_path.json", "tokenizer.json"]
    assert select_files({"id": "suno/bark-small", "engine": "bark"}, bark) == sorted(bark)
    large = ["config.json", "model.safetensors", "model.fp32-00001-of-00002.safetensors",
             "model.fp32-00002-of-00002.safetensors", "model.safetensors.index.fp32.json", "pytorch_model.bin"]
    assert select_files({"id": "openai/whisper-large-v3", "engine": "whisper"}, large) == [
        "config.json", "model.safetensors"]
    big_bark = ["config.json", "pytorch_model.bin", "coarse.pt", "text_2.pt", "speaker_embeddings_path.json"]
    assert select_files({"id": "suno/bark", "engine": "bark"}, big_bark) == [
        "config.json", "pytorch_model.bin", "speaker_embeddings_path.json"]
    kokoro = ["config.json", "kokoro-v1_0.pth", "voices/af_heart.pt", "samples/a.wav", "README.md", "eval/x.png"]
    assert select_files({"id": "hexgrad/Kokoro-82M", "engine": "kokoro"}, kokoro) == [
        "config.json", "kokoro-v1_0.pth", "voices/af_heart.pt"]


def test_download_job_lifecycle(client, env, monkeypatch):
    from voicebox_backend import downloads as dl

    def fake_plan(self, model):
        return [dl._Target(repo_id=model["id"], repo_type="model", files=["config.json"],
                           sizes={"config.json": 10}, etags={"config.json": "e" * 40})]

    def fake_download(self, job, targets):
        fake_install(env.hub, job.model_id, {"config.json": b'{"model_type":"vits"}'})
        self._set(job, downloaded_bytes=10)

    monkeypatch.setattr(dl.DownloadManager, "_plan", fake_plan)
    monkeypatch.setattr(dl.DownloadManager, "_download", fake_download)

    r = client.post("/models/download", json={"model_id": "facebook/mms-tts-eng"})
    assert r.status_code == 200
    job = r.json()["job"]
    assert set(job) == {"id", "model_id", "status", "downloaded_bytes", "total_bytes", "progress", "error"}
    for _ in range(100):
        job = client.get(f"/downloads/{job['id']}").json()["job"]
        if job["status"] not in ("queued", "downloading"):
            break
        time.sleep(0.05)
    assert job["status"] == "completed" and job["progress"] == 1.0
    assert any(j["id"] == job["id"] for j in client.get("/downloads").json()["jobs"])
    installed = [m["id"] for m in client.get("/models/installed").json()["models"]]
    assert installed == ["facebook/mms-tts-eng"]
    assert (env.support / "models.json").exists()

    assert client.post("/models/download", json={"model_id": "not a repo"}).status_code == 400
    assert client.get("/downloads/nope").status_code == 404


def test_download_cancel(client, env, monkeypatch):
    from voicebox_backend import downloads as dl

    monkeypatch.setattr(dl.DownloadManager, "_plan", lambda self, m: [])

    def slow(self, job, targets):
        while not job.cancel_event.is_set():
            time.sleep(0.02)

    monkeypatch.setattr(dl.DownloadManager, "_download", slow)
    job = client.post("/models/download", json={"model_id": "openai/whisper-base"}).json()["job"]
    again = client.post("/models/download", json={"model_id": "openai/whisper-base"}).json()["job"]
    assert again["id"] == job["id"]  # idempotent
    cancelled = client.delete(f"/downloads/{job['id']}").json()["job"]
    assert cancelled["status"] == "cancelled"
    time.sleep(0.2)
    assert client.get(f"/downloads/{job['id']}").json()["job"]["status"] == "cancelled"
