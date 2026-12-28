"""API smoke tests. Engines are stubbed, the HF cache is a temp dir, and no network is used."""

from __future__ import annotations

import io
import os
import subprocess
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
        self.kwargs: list[dict] = []

    def synthesize(self, text, voice=None, speed=1.0, language=None, params=None):
        self.calls.append(text)
        self.kwargs.append({"voice": voice, "speed": speed, "language": language, "params": params})
        n = int(self.sample_rate * 0.1)
        t = np.arange(n, dtype=np.float32) / self.sample_rate
        return (0.3 * np.sin(2 * np.pi * 440 * t)).astype(np.float32), self.sample_rate

    def voices(self):
        return [{"id": "v1", "name": "One", "language": "en-us", "gender": "female"}], "v1"


class FakeSTT:
    def __init__(self, model):
        self.model = model
        self.last_audio = None
        self.last_kwargs = None

    def transcribe(self, audio, language=None, timestamps=False, task="transcribe", params=None):
        self.last_audio = audio
        self.last_kwargs = {"language": language, "timestamps": timestamps, "task": task, "params": params}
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

    # Capability resolution is pure metadata (no weights): the stub uses the real code.
    from voicebox_backend import engines as real_engines
    from voicebox_backend.engines import kokoro_engine, transformers_tts, whisper_engine  # noqa: F401

    engines = types.ModuleType("voicebox_backend.engines")
    engines.capabilities = real_engines.capabilities
    engines.validate_params = real_engines.validate_params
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
    engines.loaded_model_ids = lambda: list(engines.loaded)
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


def test_catalog_direct_repo(client, monkeypatch):
    from voicebox_backend import registry

    def info(repo, **kwargs):
        return types.SimpleNamespace(id=repo, library_name="transformers",
                                     config={"architectures": ["VitsModel"]},
                                     tags=["custom_code"] if repo == "org/custom" else [])

    monkeypatch.setattr(registry, "_hub_api", lambda: types.SimpleNamespace(model_info=info))
    params = {"task": "tts", "search": "org/voice", "supported_only": True}
    result = client.get("/models/catalog", params=params).json()
    assert result["next_cursor"] is None and result["models"][0]["engine"] == "vits"
    other = client.get("/models/catalog", params={**params, "task": "stt"}).json()
    assert not other["models"] and "Text to Speech" in other["notice"]
    custom = client.get("/models/catalog", params={**params, "search": "org/custom"}).json()
    assert not custom["models"] and "custom model code" in custom["notice"]
    mismatch = client.get("/models/catalog", params={"task": "stt", "search": "org/custom",
                                                    "supported_only": False}).json()
    assert not mismatch["models"] and "custom model code" in mismatch["notice"]
    local = client.get("/models/catalog", params={**params, "search": "openai/whisper-tiny", "task": "stt"}).json()
    assert local["models"][0]["engine"] == "whisper"


def test_catalog_resolves_alias_and_partial_id(client, monkeypatch, env):
    from voicebox_backend import registry

    fake_install(env.hub, "org/voice", {"config.json": b'{"model_type":"vits"}', "model.safetensors": b"z"})

    def info(repo, **kwargs):
        if repo == "org/old-name":
            return _row("org/voice")
        raise LookupError(repo)

    hub = types.SimpleNamespace(model_info=info, list_models=lambda **kwargs: iter([_row("org/voice")]))
    monkeypatch.setattr(registry, "_hub_api", lambda: hub)
    registry.clear_caches()
    for search in ["org/old-name", "org/voi"]:
        result = client.get("/models/catalog", params={"task": "tts", "search": search}).json()
        assert not result["offline"] and result["models"][0]["id"] == "org/voice"
        assert result["models"][0]["installed"]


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
    assert supported and all(m["supported"] for m in supported)
    assert {m["id"] for m in supported} == {"hexgrad/Kokoro-82M", "hexgrad/Kokoro-82M-v1.1-zh",
                                            "facebook/mms-tts-fra", "org/some-tts"}


def _paged_hub(monkeypatch, rows_by_filter, page_size=3):
    """Fake HfApi whose list_models yields `rows` lazily, counting how many were consumed."""
    from voicebox_backend import registry

    state = {"calls": [], "consumed": 0}

    def list_models(**kwargs):
        state["calls"].append(kwargs)
        assert kwargs.get("limit") is None, "the catalog must page through the Hub, not cap it"
        for row in rows_by_filter(kwargs):
            state["consumed"] += 1
            yield row

    monkeypatch.setattr(registry, "_hub_api", lambda: types.SimpleNamespace(list_models=list_models))
    registry.clear_caches()
    return state


def _row(id, library_name="transformers", tags=("transformers", "vits"), pipeline_tag="text-to-speech"):
    return types.SimpleNamespace(id=id, library_name=library_name, tags=list(tags), pipeline_tag=pipeline_tag,
                                 gated=False, downloads=1, likes=0, safetensors=None, config=None)


def test_catalog_pages_through_everything_with_cursor(client, monkeypatch):
    rows = []
    for i in range(130):
        rows.append(_row(f"org/vits-{i:03d}"))
        if i % 3 == 0:
            rows.append(_row(f"org/remote-{i:03d}", tags=("transformers", "vits", "custom_code")))
    state = _paged_hub(monkeypatch, lambda kwargs: iter(rows))

    seen, cursor, pages = [], None, 0
    while True:
        params = {"task": "tts", "supported_only": "true", "limit": 50}
        if cursor:
            params["cursor"] = cursor
        body = client.get("/models/catalog", params=params).json()
        assert body["offline"] is False
        seen += [m["id"] for m in body["models"]]
        pages += 1
        cursor = body["next_cursor"]
        if cursor is None:
            break
        # Lazy: a page never consumes far more of the Hub listing than it needs.
        assert state["consumed"] < len(rows)
    vits = [r.id for r in rows if r.id.startswith("org/vits")]
    # Official Kokoro checkpoints aren't tagged transformers; they're merged first.
    assert seen[:2] == ["hexgrad/Kokoro-82M", "hexgrad/Kokoro-82M-v1.1-zh"]
    assert seen[2:] == vits  # every supported model, in Hub order, no duplicates, no cap
    assert pages == 3
    assert all(call["filter"] == "transformers" for call in state["calls"])
    assert len(state["calls"]) == 1  # one iterator shared by all pages of the query


def test_supported_search_keeps_every_kokoro_checkpoint_once(client, monkeypatch):
    rows = [
        _row("hexgrad/Kokoro-82M-v1.1-zh", library_name=None, tags=("text-to-speech", "zh")),  # already merged
        _row("someone/kokoro-onnx", library_name=None, tags=("onnx",)),
        _row("org/vits-style"),
    ]
    state = _paged_hub(monkeypatch, lambda kwargs: iter(rows))
    params = {"task": "tts", "search": "kokoro", "supported_only": "true", "limit": 2}
    first = client.get("/models/catalog", params=params).json()
    assert [m["id"] for m in first["models"]] == ["hexgrad/Kokoro-82M", "hexgrad/Kokoro-82M-v1.1-zh"]
    zh = first["models"][1]
    assert zh["supported"] and zh["engine"] == "kokoro" and zh["task"] == "tts" and zh["has_voices"]
    second = client.get("/models/catalog", params={**params, "cursor": first["next_cursor"]}).json()
    assert [m["id"] for m in second["models"]] == ["org/vits-style"], second
    assert second["next_cursor"] is None, second
    assert state["calls"][0]["filter"] == "transformers"
    only_zh = client.get("/models/catalog", params={**params, "search": "v1.1"}).json()["models"]
    assert [m["id"] for m in only_zh][:1] == ["hexgrad/Kokoro-82M-v1.1-zh"]
    stt = client.get("/models/catalog", params={**params, "task": "stt"}).json()["models"]
    assert not any("Kokoro" in m["id"] for m in stt)


def test_catalog_cursor_survives_expiry_and_rejects_garbage(client, monkeypatch):
    from voicebox_backend import registry

    rows = [_row(f"org/vits-{i}") for i in range(10)]
    _paged_hub(monkeypatch, lambda kwargs: iter(rows))
    first = client.get("/models/catalog", params={"task": "tts", "search": "vits", "limit": 4,
                                                  "supported_only": "true"}).json()
    assert [m["id"] for m in first["models"]] == [f"org/vits-{i}" for i in range(4)]
    registry.clear_caches()  # server state gone: the offset is re-derived
    second = client.get("/models/catalog", params={"task": "tts", "search": "vits", "limit": 4,
                                                   "supported_only": "true", "cursor": first["next_cursor"]}).json()
    assert [m["id"] for m in second["models"]] == [f"org/vits-{i}" for i in range(4, 8)]
    third = client.get("/models/catalog", params={"task": "tts", "search": "vits", "limit": 4,
                                                  "supported_only": "true", "cursor": second["next_cursor"]}).json()
    assert [m["id"] for m in third["models"]] == ["org/vits-8", "org/vits-9"] and third["next_cursor"] is None
    assert client.get("/models/catalog", params={"task": "tts", "cursor": "abc:xyz"}).status_code == 400


def test_catalog_deadline_returns_partial_page(client, monkeypatch):
    from voicebox_backend import registry

    def slow(kwargs):
        for i in range(100):
            if i == 3:
                time.sleep(0.6)
            yield _row(f"org/vits-{i}")

    _paged_hub(monkeypatch, slow)
    monkeypatch.setattr(registry, "_CATALOG_TIMEOUT", 0.3)
    body = client.get("/models/catalog", params={"task": "tts", "limit": 50}).json()
    assert body["offline"] is False and 1 <= len(body["models"]) < 50
    assert body["next_cursor"] is not None
    time.sleep(0.5)  # let the worker finish its pending row
    more = client.get("/models/catalog", params={"task": "tts", "limit": 50, "cursor": body["next_cursor"]}).json()
    ids = [m["id"] for m in body["models"]] + [m["id"] for m in more["models"]]
    assert len(ids) == len(set(ids)) and ids[0] == "org/vits-0"


def test_concurrent_first_pages_and_mid_listing_timeouts_keep_a_cursor(client, monkeypatch):
    """`next_cursor` is null only once the Hub listing is truly exhausted."""
    from concurrent.futures import ThreadPoolExecutor

    import requests

    from voicebox_backend import registry

    rows = [_row(f"org/vits-{i:03d}") for i in range(300)]
    state = {"listings": 0}

    def listing(kwargs):
        state["listings"] += 1
        first = state["listings"] == 1
        time.sleep(0.2)  # a slow first Hub response, so identical requests overlap
        for i, row in enumerate(rows):
            if first and i == 50:
                raise requests.exceptions.ReadTimeout("read timed out")  # socket timeout mid-listing
            yield row

    _paged_hub(monkeypatch, listing)
    params = {"task": "tts", "sort": "downloads", "supported_only": True, "limit": 40}
    # The sheet's reload on appear and on backend-ready race with identical first-page requests.
    with ThreadPoolExecutor(max_workers=2) as pool:
        bodies = list(pool.map(lambda _: registry.catalog(**params), range(2)))
    for body in bodies:
        assert body["offline"] is False and len(body["models"]) == 40 and body["next_cursor"]
    assert bodies[0]["next_cursor"] == bodies[1]["next_cursor"]
    seen = [m["id"] for m in bodies[0]["models"]]
    cursor = bodies[0]["next_cursor"]
    # The listing breaks after 50 rows: a partial page that still resumes, then a replayed listing.
    partial = registry.catalog(**params, cursor=cursor)
    assert partial["offline"] is False and partial["next_cursor"] and 0 < len(partial["models"]) < 40
    cursor = partial["next_cursor"]
    seen += [m["id"] for m in partial["models"]]
    while cursor:
        body = registry.catalog(**params, cursor=cursor)
        assert body["offline"] is False and (body["models"] or body["next_cursor"] is None)
        seen += [m["id"] for m in body["models"]]
        cursor = body["next_cursor"]
    assert seen == ["hexgrad/Kokoro-82M", "hexgrad/Kokoro-82M-v1.1-zh"] + [r.id for r in rows]


def test_catalog_later_page_offline_keeps_cursor(client, monkeypatch):
    rows = [_row(f"org/vits-{i}") for i in range(6)]
    fail = {"on": False}

    def listing(kwargs):
        for i, row in enumerate(rows):
            if fail["on"] and i >= 2:
                raise OSError("network down")
            yield row

    _paged_hub(monkeypatch, listing)
    first = client.get("/models/catalog", params={"task": "tts", "limit": 2}).json()
    fail["on"] = True
    from voicebox_backend import registry
    registry.clear_caches()
    body = client.get("/models/catalog", params={"task": "tts", "limit": 2, "cursor": first["next_cursor"]}).json()
    assert body["offline"] is True and body["models"] == [] and body["next_cursor"] == first["next_cursor"]


def test_parakeet_after_reinstall(client, env, monkeypatch):
    from voicebox_backend import registry

    repo = "org/ctc"
    info = _row(repo, tags=("transformers", "parakeet_ctc"), pipeline_tag="automatic-speech-recognition")
    info.config = {"model_type": "parakeet_ctc", "architectures": ["ParakeetForCTC"]}
    monkeypatch.setattr(registry, "_HAS_LIBROSA", True)
    model = registry.model_from_hub_info(info)
    assert model["supported"] and model["engine"] == "transformers-asr"
    fake_install(env.hub, repo, {"config.json": b'{"model_type":"parakeet_ctc"}', "model.safetensors": b"z"})
    registry.save_metadata(model, complete=True)
    assert registry.get_model(repo)["supported"]

    monkeypatch.setattr(registry, "_HAS_LIBROSA", False)
    assert not registry.detect_support(repo, model_type="parakeet_ctc")["supported"]
    assert not registry.model_from_hub_info(info)["supported"]
    local = registry.get_model(repo)
    assert local["installed"] and not local["supported"] and "librosa" in local["unsupported_reason"]
    body = client.get("/models/catalog", params={"task": "stt", "search": repo, "supported_only": True}).json()
    assert body["models"] == [] and "librosa" in body["notice"]
    assert registry.detect_support("org/voice", library_name="transformers",
                                   architectures=["Wav2Vec2ForCTC"])["supported"] is False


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


@pytest.mark.skipif(not Path("/usr/bin/afconvert").exists(), reason="macOS audio conversion")
def test_decode_m4a(tmp_path):
    from voicebox_backend.server import decode_audio

    source, target = tmp_path / "tone.wav", tmp_path / "tone.m4a"
    source.write_bytes(wav_bytes())
    subprocess.run(["/usr/bin/afconvert", "-f", "m4af", "-d", "aac", source, target], check=True)
    audio = decode_audio(target.read_bytes(), target.name)
    assert audio.ndim == 1 and audio.dtype == np.float32
    assert abs(len(audio) - 8000) < 800 and np.abs(audio).max() > 0.01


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


def test_load_and_loaded_models(client, env):
    assert client.get("/models/loaded").json() == {"models": []}
    # Not installed yet → 409, nothing loaded.
    assert client.post("/models/facebook/mms-tts-eng/load").status_code == 409
    fake_install(env.hub, "facebook/mms-tts-eng", {"config.json": b'{"model_type":"vits"}', "model.safetensors": b"w"})
    from voicebox_backend import registry
    registry.clear_caches()
    r = client.post("/models/facebook/mms-tts-eng/load")
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["loaded"] is True and body["model_id"] == "facebook/mms-tts-eng"
    assert body["load_seconds"] >= 0
    assert client.get("/models/loaded").json() == {"models": ["facebook/mms-tts-eng"]}
    client.post("/models/facebook/mms-tts-eng/unload")
    assert client.get("/models/loaded").json() == {"models": []}
    assert client.post("/models/nope/missing/load").status_code == 404


def test_idle_models_are_unloaded_but_never_mid_request(client, env, monkeypatch):
    import threading

    from voicebox_backend import registry, server

    monkeypatch.setenv("VOICEBOX_IDLE_UNLOAD_SECONDS", "60")
    fake_install(env.hub, "facebook/mms-tts-eng", {"config.json": b'{"model_type":"vits"}', "model.safetensors": b"w"})
    registry.clear_caches()
    assert client.post("/models/facebook/mms-tts-eng/load").status_code == 200
    now = time.monotonic()
    unloaded, due = server.unload_idle_models(now=now)
    assert unloaded == [] and 0 < due <= 60  # just used: due within the idle window

    # A request in flight holds the inference lock: the idle check waits and then re-checks.
    release = threading.Event()

    def busy():
        with server._inference_lock:  # what _run_locked does around a request
            release.wait(1)
            server._last_used["facebook/mms-tts-eng"] = time.monotonic()

    worker = threading.Thread(target=busy)
    worker.start()
    time.sleep(0.05)
    server._last_used["facebook/mms-tts-eng"] = now - 120
    result: list = []
    checker = threading.Thread(target=lambda: result.append(server.unload_idle_models()))
    checker.start()
    time.sleep(0.1)
    assert checker.is_alive() and "facebook/mms-tts-eng" in env.engines.loaded
    release.set()
    worker.join()
    checker.join()
    assert result[0][0] == [] and "facebook/mms-tts-eng" in env.engines.loaded

    server._last_used["facebook/mms-tts-eng"] = time.monotonic() - 120
    assert server.unload_idle_models()[0] == ["facebook/mms-tts-eng"]
    assert client.get("/models/loaded").json() == {"models": []}
    monkeypatch.setenv("VOICEBOX_IDLE_UNLOAD_SECONDS", "0")
    assert server.unload_idle_models() == ([], None)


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


# --------------------------------------------------------------------------- capabilities + params

def test_capabilities_for_every_curated_model(client):
    from voicebox_backend import registry

    for model in registry.curated_models():
        r = client.get(f"/models/{model['id']}/capabilities")
        assert r.status_code == 200, (model["id"], r.text)
        body = r.json()
        assert set(body) == {"model_id", "engine", "task", "parameters", "samples"}
        assert body["model_id"] == model["id"] and body["engine"] == model["engine"]
        assert body["task"] == model["task"]
        ids = [p["id"] for p in body["parameters"]]
        assert len(ids) == len(set(ids))
        assert not {"voice", "language"} & set(ids)
        if model["task"] == "tts":
            assert body["samples"], model["id"]
        else:
            assert "timestamps" in ids


def test_capabilities_resolve_voice_and_language(client):
    us = client.get("/models/hexgrad/Kokoro-82M/capabilities").json()
    gb = client.get("/models/hexgrad/Kokoro-82M/capabilities", params={"voice": "bm_george"}).json()
    es = client.get("/models/hexgrad/Kokoro-82M/capabilities", params={"voice": "ef_dora"}).json()
    lang = client.get("/models/hexgrad/Kokoro-82M/capabilities",
                      params={"voice": "af_heart", "language": "fr-fr"}).json()
    assert "kˈOkəɹO" in us["samples"][0]["text"]
    assert "kˈQkəɹQ" in gb["samples"][0]["text"]
    assert [p["id"] for p in us["parameters"]] == ["speed"]
    for body in (es, lang):
        assert not any("[" in s["text"] for s in body["samples"])
    assert es["samples"][0]["text"].startswith("¡Hola!")
    assert lang["samples"][0]["text"].startswith("Bonjour")


def test_capabilities_read_installed_config_without_loading(client, env):
    fake_install(env.hub, "facebook/mms-tts-eng", {
        "config.json": b'{"model_type":"vits","noise_scale":0.5,"noise_scale_duration":0.7}',
        "tokenizer_config.json": b'{"normalize":true,"phonemize":false,"is_uroman":false}',
        "model.safetensors": b"w",
    })
    body = client.get("/models/facebook/mms-tts-eng/capabilities").json()
    defaults = {p["id"]: p["default"] for p in body["parameters"]}
    assert defaults["noise_scale"] == 0.5 and defaults["noise_scale_duration"] == 0.7
    assert not env.engines.loaded  # nothing was loaded


def test_capabilities_unknown_and_unsupported(client, env):
    fake_install(env.hub, "someone/chat-llm", {"config.json": b'{"model_type":"llama"}', "model.safetensors": b"w"})
    r = client.get("/models/nobody/nothing/capabilities")
    assert r.status_code == 404 and r.json()["detail"] == "Unknown model 'nobody/nothing'."
    r = client.get("/models/someone/chat-llm/capabilities")
    assert r.status_code == 422
    assert r.json()["detail"].startswith("chat-llm isn't supported:")


def _install_mms(env):
    fake_install(env.hub, "facebook/mms-tts-eng", {"config.json": b'{"model_type":"vits"}', "model.safetensors": b"w"})


def test_tts_params_validated_in_plain_language(client, env):
    _install_mms(env)

    def post(params, **extra):
        return client.post("/tts", json={"model_id": "facebook/mms-tts-eng", "text": "Hello.", "params": params, **extra})

    r = post({"x": 1})
    assert r.status_code == 422 and r.json() == {"detail": "Unknown setting 'x' for MMS English."}
    r = post({"noise_scale": 3})
    assert r.status_code == 422 and r.json()["detail"] == "Expressiveness must be between 0 and 1.5."
    r = post({"seed": 1.5})
    assert r.status_code == 422 and r.json()["detail"] == "Seed must be a whole number."
    r = post({"noise_scale": "loud"})
    assert r.status_code == 422 and r.json()["detail"] == "Expressiveness must be a number."
    r = post([1, 2])
    assert r.status_code == 422 and r.json()["detail"] == "Settings must be a JSON object."
    assert not env.engines.loaded  # rejected before any model load


def test_tts_params_reach_the_engine(client, env):
    _install_mms(env)
    r = client.post("/tts", json={
        "model_id": "facebook/mms-tts-eng", "text": "Hello there.", "speed": 1.2,
        "params": {"noise_scale": "0.8", "seed": "42", "noise_scale_duration": None, "speed": 1.5},
    })
    assert r.status_code == 200, r.text
    call = env.engines.loaded["facebook/mms-tts-eng"].kwargs[-1]
    assert call["speed"] == 1.5  # params.speed wins over the top-level field
    assert call["params"] == {"noise_scale": 0.8, "seed": 42}

    # Without params the request works exactly as before.
    r = client.post("/tts", json={"model_id": "facebook/mms-tts-eng", "text": "Hello.", "speed": 1.2})
    assert r.status_code == 200
    call = env.engines.loaded["facebook/mms-tts-eng"].kwargs[-1]
    assert call["speed"] == 1.2 and call["params"] == {}


def test_stt_params_form_field(client, env):
    fake_install(env.hub, "openai/whisper-tiny", {"config.json": b'{"model_type":"whisper"}', "model.safetensors": b"m"})

    def post(**data):
        return client.post("/stt", files={"file": ("clip.wav", wav_bytes(), "audio/wav")},
                           data={"model_id": "openai/whisper-tiny", **data})

    r = post(params='{"timestamps": "word", "num_beams": "2", "initial_prompt": "  Kokoro, VoiceBox "}')
    assert r.status_code == 200, r.text
    kw = env.engines.loaded["openai/whisper-tiny"].last_kwargs
    assert kw["timestamps"] is True
    assert kw["params"] == {"timestamps": "word", "num_beams": 2, "initial_prompt": "Kokoro, VoiceBox"}

    r = post(timestamps="true", params='{"timestamps": "none"}')
    assert r.status_code == 200 and r.json()["segments"] == []
    assert env.engines.loaded["openai/whisper-tiny"].last_kwargs["timestamps"] is False

    assert post(params="").status_code == 200
    r = post(params="{not json")
    assert r.status_code == 422 and r.json()["detail"] == "Settings must be a JSON object."
    r = post(params='{"beam": 3}')
    assert r.status_code == 422 and r.json()["detail"] == "Unknown setting 'beam' for Whisper Tiny."
    r = post(params='{"num_beams": 9}')
    assert r.status_code == 422 and r.json()["detail"] == "Beam size must be between 1 and 5."
    r = post(params='{"timestamps": "chars"}')
    assert r.status_code == 422 and r.json()["detail"] == "Timestamps must be one of 'none', 'segment', 'word'."
