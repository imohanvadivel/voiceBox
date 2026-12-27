"""Retention regressions; all inference/network work is synthetic, with no downloads."""

import gc
import asyncio
import subprocess
import sys
import threading
import time
import types
import weakref
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from voicebox_backend import downloads, engines, registry  # noqa: E402
from voicebox_backend.engines import base  # noqa: E402
from voicebox_backend.locks import KeyedLocks  # noqa: E402


def test_model_locks_release_keys_including_waiters_and_exceptions():
    pool = KeyedLocks()
    active = 0
    peak = 0

    def work(_):
        nonlocal active, peak
        with pool.hold("same-model"):
            active += 1
            peak = max(active, peak)
            time.sleep(0.001)
            active -= 1

    with ThreadPoolExecutor(max_workers=12) as executor:
        list(executor.map(work, range(48)))
    assert peak == 1
    for index in range(2000):
        with pytest.raises(ValueError), pool.hold(str(index)):
            raise ValueError("test failure")
    assert not pool._entries


def test_hub_caches_bound_search_history_and_expire(monkeypatch):
    registry.clear_caches()
    monkeypatch.setattr(registry, "model_from_hub_info", lambda info: {"id": info.id})
    monkeypatch.setattr(registry, "_hub_api", lambda: types.SimpleNamespace(
        model_info=lambda model_id, **kwargs: types.SimpleNamespace(id=model_id),
        list_models=lambda **kwargs: [types.SimpleNamespace(id=kwargs["search"])]))
    for index in range(200):
        registry.fetch_hub_model(f"owner/model-{index}")
        registry.catalog_page("tts", str(index), "downloads", False, 1)
    assert len(registry._info_cache) == registry._INFO_CACHE_LIMIT
    assert len(registry._catalog_cache) == registry._CATALOG_CACHE_LIMIT
    assert len(registry._catalog_keys) <= registry._CATALOG_CACHE_LIMIT + 1
    monkeypatch.setattr(registry, "_INFO_TTL", -1)
    monkeypatch.setattr(registry, "_CATALOG_TTL", -1)
    registry.fetch_hub_model("owner/expired")
    registry.catalog_page("tts", "expired", "downloads", False, 1)
    assert not registry._info_cache and not registry._catalog_cache


def test_timed_out_catalog_requests_cannot_accumulate_threads(monkeypatch):
    monkeypatch.setattr(registry, "_catalog_workers", threading.BoundedSemaphore(2))
    release = threading.Event()
    finished = threading.Event()
    calls = 0
    done = 0
    guard = threading.Lock()

    def stalled():
        nonlocal calls, done
        with guard:
            calls += 1
        release.wait(2)
        with guard:
            done += 1
            if done == 2:
                finished.set()

    try:
        for _ in range(50):
            with pytest.raises(registry.CatalogUnavailable):
                registry._with_deadline(stalled, 0.01)
        assert calls == 2
    finally:
        release.set()
        assert finished.wait(2)


def test_stalled_hub_requests_time_out_and_free_catalog_slots(monkeypatch):
    """Requests the network swallows must fail on their own: abandoned workers hold catalog slots."""
    import json
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    from huggingface_hub import HfApi, configure_http_backend, constants

    recovered = threading.Event()
    teardown = threading.Event()

    class Hub(BaseHTTPRequestHandler):
        def do_GET(self):
            if not recovered.is_set():
                teardown.wait(30)  # a dropped connection: accepted, never answered
                return
            body = json.dumps([{"id": "org/vits-1", "pipeline_tag": "text-to-speech", "library_name": "transformers",
                                "tags": ["transformers", "vits"], "downloads": 1, "likes": 0}]).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Hub)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    endpoint = f"http://127.0.0.1:{server.server_address[1]}"
    monkeypatch.setenv("NO_PROXY", "127.0.0.1")
    monkeypatch.setattr(constants, "HF_HUB_OFFLINE", False)
    monkeypatch.setattr(constants, "HF_HUB_ETAG_TIMEOUT", 0.5)
    monkeypatch.setattr(constants, "HF_HUB_DOWNLOAD_TIMEOUT", 0.5)
    monkeypatch.setattr(registry, "_hub_http_ready", False)
    monkeypatch.setattr(registry, "_catalog_workers", threading.BoundedSemaphore(4))
    monkeypatch.setattr(registry, "_CATALOG_TIMEOUT", 0.1)  # the app gives up before the socket does
    hub_api = registry._hub_api
    monkeypatch.setattr(registry, "_hub_api", lambda: (hub_api(), HfApi(endpoint=endpoint, token=False))[1])
    registry.clear_caches()
    try:
        for index in range(4):
            with pytest.raises(registry.CatalogUnavailable):
                registry.catalog_page("tts", f"search-{index}", "downloads", False, 10)
        recovered.set()  # network is back; the four abandoned requests are still unanswered
        deadline = time.monotonic() + 5
        while True:
            try:
                fresh = registry.catalog_page("tts", "fresh", "downloads", False, 10)
                break
            except registry.CatalogUnavailable:
                assert time.monotonic() < deadline, "abandoned Hub requests never released their slots"
                time.sleep(0.05)
        assert [m["id"] for m in fresh[0]] == ["org/vits-1"]
        retried, _ = registry.catalog_page("tts", "search-0", "downloads", False, 10)  # the same search recovers
        assert [m["id"] for m in retried] == ["org/vits-1"]
    finally:
        teardown.set()
        server.shutdown()
        server.server_close()
        configure_http_backend()
        registry.clear_caches()


def test_query_that_failed_while_waiting_reports_unavailable():
    query = registry._CatalogQuery("q", "tts", None, "downloads", False)
    query.failed = True  # another request's pull failed while this one waited for the lock
    with pytest.raises(registry.CatalogUnavailable):
        query.pull(10, threading.Event())


class Payload:
    def __init__(self):
        self.bytes = bytearray(256_000)


def test_parallel_model_loads_stay_bounded_and_release_weights(monkeypatch):
    engines.unload_all()
    monkeypatch.setattr(engines, "free_device_memory", lambda: None)
    monkeypatch.setattr(base, "free_device_memory", lambda: None)
    references = []

    class TestEngine(base.TTSEngine):
        active = 0
        peak = 0

        def load(self):
            self.weights = Payload()
            references.append(weakref.ref(self.weights))
            type(self).active += 1
            type(self).peak = max(type(self).peak, type(self).active)
            time.sleep(0.002)

        def unload(self):
            if getattr(self, "weights", None) is not None:
                type(self).active -= 1
            super().unload()

        def synthesize(self, *args, **kwargs):
            raise NotImplementedError

    monkeypatch.setattr(engines, "_engine_factory", lambda _: TestEngine)
    try:
        with ThreadPoolExecutor(max_workers=12) as executor:
            list(executor.map(lambda index: engines.get_engine({"id": str(index), "engine": "vits"}), range(36)))
        assert TestEngine.peak <= engines.MAX_LOADED
        assert sum(reference() is not None for reference in references) == engines.MAX_LOADED
    finally:
        engines.unload_all()
    gc.collect()
    assert TestEngine.active == 0 and all(reference() is None for reference in references)


def test_failed_model_load_releases_partial_weights(monkeypatch):
    engines.unload_all()
    monkeypatch.setattr(engines, "free_device_memory", lambda: None)
    monkeypatch.setattr(base, "free_device_memory", lambda: None)
    references = []

    class FailingEngine(base.TTSEngine):
        def load(self):
            self.weights = Payload()
            references.append(weakref.ref(self.weights))
            raise RuntimeError("partial load failed")

        def synthesize(self, *args, **kwargs):
            raise NotImplementedError

    monkeypatch.setattr(engines, "_engine_factory", lambda _: FailingEngine)
    with pytest.raises(RuntimeError, match="partial load failed"):
        engines.get_engine({"id": "failed", "engine": "vits"})
    gc.collect()
    assert not engines.loaded_model_ids() and all(reference() is None for reference in references)


def test_request_keeps_model_loaded_until_work_finishes(monkeypatch):
    from voicebox_backend import server
    engines.unload_all()
    monkeypatch.setattr(engines, "free_device_memory", lambda: None)
    monkeypatch.setattr(base, "free_device_memory", lambda: None)

    class TestEngine(base.TTSEngine):
        def load(self):
            self.weights = Payload()

        def synthesize(self, *args, **kwargs):
            raise NotImplementedError

    monkeypatch.setattr(engines, "_engine_factory", lambda _: TestEngine)
    entered = threading.Event()

    def first_request():
        engine = engines.get_engine({"id": "first", "engine": "vits"})
        entered.set()
        time.sleep(0.05)
        assert engine.weights is not None, "Another request evicted an engine still in use"

    def other_request():
        assert entered.wait(2)
        for model_id in ["second", "third"]:
            engines.get_engine({"id": model_id, "engine": "vits"})

    async def exercise():
        first = asyncio.create_task(server._run_locked("first", first_request))
        while not entered.is_set():
            await asyncio.sleep(0.001)
        await asyncio.gather(first, server._run_locked("other", other_request))

    try:
        asyncio.run(exercise())
    finally:
        engines.unload_all()


def test_download_history_and_workers_are_bounded(monkeypatch):
    monkeypatch.setattr(registry, "set_active_download_provider", lambda _: None)
    manager = downloads.DownloadManager()
    for index in range(200):
        job = downloads.Job(model_id=f"owner/model-{index}", status="completed", finished_at=time.time())
        manager._jobs[job.id] = job
    manager._prune()
    assert len(manager._jobs) == downloads.MAX_FINISHED_JOBS
    for index in range(downloads.MAX_ACTIVE_JOBS):
        job = downloads.Job(model_id=f"owner/active-{index}")
        manager._jobs[job.id] = job
    with pytest.raises(downloads.DownloadError, match="three model downloads"):
        manager.start("owner/one-too-many")
    assert len(manager.active_model_ids()) == downloads.MAX_ACTIVE_JOBS


def test_download_error_stream_and_process_handles_are_released(monkeypatch):
    monkeypatch.setattr(registry, "set_active_download_provider", lambda _: None)
    real_popen = subprocess.Popen
    processes = []

    def failed_download(*args, **kwargs):
        process = real_popen([sys.executable, "-c", "import sys; sys.stderr.write('x' * 200000); sys.exit(1)"], **kwargs)
        processes.append(process)
        return process

    monkeypatch.setattr(downloads.subprocess, "Popen", failed_download)
    manager = downloads.DownloadManager()
    job = downloads.Job(model_id="owner/test")
    with pytest.raises(RuntimeError) as failure:
        manager._download(job, [])
    assert len(str(failure.value)) <= 65536
    assert job.process is None
    assert processes[0].poll() is not None and processes[0].stderr.closed
