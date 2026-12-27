"""Background model downloads with progress, cancellation and deletion.

Each job runs in a daemon thread that supervises a child process doing the actual
`huggingface_hub.snapshot_download` calls. A child process (rather than an in-process
call) lets us cancel instantly and cleanly by terminating it, which snapshot_download
does not support otherwise. Progress is measured by watching the blob files appear in
the cache (`blobs/<etag>` and `blobs/<etag>.incomplete`) against the expected sizes from
`HfApi.model_info(files_metadata=True)`.

Run as a module (`python -m voicebox_backend.downloads '<json spec>'`) it is the child.
"""

from __future__ import annotations

import json
import logging
import os
import shutil
import subprocess
import sys
import threading
import time
import uuid
from dataclasses import dataclass, field
from collections import deque
from fnmatch import fnmatch
from pathlib import Path
from typing import Any

from . import config, registry

log = logging.getLogger("voicebox.downloads")

ACTIVE_STATES = {"queued", "downloading"}
FINISHED_KEEP_SECONDS = 600.0
MAX_FINISHED_JOBS = 64
MAX_ACTIVE_JOBS = 3
POLL_INTERVAL = 0.4

# --------------------------------------------------------------------------- file selection

_SKIP_DIRS = ("onnx/", "tflite/", "openvino/", "coreml/", "mlx/", "samples/", "eval/", "runs/",
              ".github/", "flax/", "tf/", "gguf/")
_SKIP_EXTS = (".onnx", ".onnx_data", ".tflite", ".h5", ".msgpack", ".ckpt", ".gguf", ".mlmodel",
              ".wav", ".mp3", ".flac", ".ogg", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".pdf",
              ".md", ".ot", ".tar", ".gz", ".zip", ".mlpackage")
_AUX_EXTS = (".json", ".txt", ".model", ".spm", ".npy", ".npz", ".tiktoken", ".vocab", ".bpe",
             ".yaml", ".yml", ".py", ".tsv", ".pt")  # .pt: small voice/speaker tensors
_WEIGHT_EXTS = (".safetensors", ".bin", ".pth")
# Also matches sharded variants such as `model.fp32-00001-of-00002.safetensors`.
_VARIANT_MARKERS = (".fp32.", ".fp16.", ".bf16.", ".int8.", "-fp16.", "-fp32.", ".q4.", ".q8.",
                    ".fp32-", ".fp16-", ".bf16-")


def _is_variant(path: str) -> bool:
    name = path.rsplit("/", 1)[-1]
    return any(m in name for m in _VARIANT_MARKERS)


def select_files(model: dict[str, Any], files: list[str]) -> list[str]:
    """Pick the files needed to run `model` out of the repo's file list."""
    if model.get("engine") == "kokoro":
        weights = registry.KOKORO_REPOS.get(model["id"])
        picked = [f for f in files if f == "config.json" or f == weights or
                  (f.startswith("voices/") and f.endswith(".pt"))]
        if weights and weights not in picked:
            picked += [f for f in files if f.endswith(".pth") and "/" not in f]
        return sorted(set(picked))

    candidates = [f for f in files
                  if not f.startswith(_SKIP_DIRS) and not f.lower().endswith(_SKIP_EXTS)
                  and not f.startswith(".")]

    aux = [f for f in candidates if f.lower().endswith(_AUX_EXTS)]
    weights = [f for f in candidates if f.lower().endswith(_WEIGHT_EXTS)]

    safetensors = [f for f in weights if f.endswith(".safetensors")]
    if safetensors:
        chosen = safetensors
        aux = [f for f in aux if not f.endswith(".bin.index.json")]
    else:
        chosen = [f for f in weights if f.endswith(".bin")] or [f for f in weights if f.endswith(".pth")]
        aux = [f for f in aux if not f.endswith(".safetensors.index.json")]

    # Prefer the canonical precision when a repo ships several variants.
    canonical = [f for f in chosen if not _is_variant(f)]
    if canonical:
        chosen = canonical
        aux = [f for f in aux if not (".index." in f.rsplit("/", 1)[-1] and _is_variant(f))]

    # Root-level .pt files next to real weights are original-framework checkpoints
    # (suno/bark ships ~17 GB of them); transformers never reads them.
    if chosen:
        aux = [f for f in aux if not (f.endswith(".pt") and "/" not in f)]

    # Training artifacts never needed for inference.
    aux = [f for f in aux if f.rsplit("/", 1)[-1] not in {"training_args.bin", "optimizer.pt", "scheduler.pt",
                                                          "rng_state.pth", "trainer_state.json"}]
    chosen = [f for f in chosen if f.rsplit("/", 1)[-1] not in {"training_args.bin", "optimizer.bin"}]
    return sorted(set(aux + chosen))


# --------------------------------------------------------------------------- jobs

@dataclass
class _Target:
    repo_id: str
    repo_type: str
    files: list[str]
    sizes: dict[str, int]       # filename -> bytes
    etags: dict[str, str]       # filename -> blob name in cache

    @property
    def total(self) -> int:
        return sum(self.sizes.values())

    def blobs_dir(self) -> Path:
        prefix = {"model": "models", "dataset": "datasets", "space": "spaces"}[self.repo_type]
        return config.hf_hub_cache() / f"{prefix}--{self.repo_id.replace('/', '--')}" / "blobs"

    def bytes_on_disk(self) -> int:
        blobs = self.blobs_dir()
        if not blobs.is_dir():
            return 0
        done = 0
        for name, etag in self.etags.items():
            expected = self.sizes.get(name, 0)
            for candidate in (blobs / etag, blobs / f"{etag}.incomplete"):
                try:
                    done += min(candidate.stat().st_size, expected or candidate.stat().st_size)
                    break
                except OSError:
                    continue
        return done


@dataclass
class Job:
    model_id: str
    id: str = field(default_factory=lambda: str(uuid.uuid4()))
    status: str = "queued"
    downloaded_bytes: int = 0
    total_bytes: int | None = None
    error: str | None = None
    created_at: float = field(default_factory=time.time)
    finished_at: float | None = None
    cancel_event: threading.Event = field(default_factory=threading.Event, repr=False)
    process: subprocess.Popen | None = field(default=None, repr=False)
    thread: threading.Thread | None = field(default=None, repr=False)

    @property
    def active(self) -> bool:
        return self.status in ACTIVE_STATES

    def to_dict(self) -> dict[str, Any]:
        total = self.total_bytes
        if self.status == "completed":
            progress = 1.0
        elif total:
            progress = max(0.0, min(self.downloaded_bytes / total, 0.999))
        else:
            progress = 0.0
        return {
            "id": self.id,
            "model_id": self.model_id,
            "status": self.status,
            "downloaded_bytes": int(self.downloaded_bytes),
            "total_bytes": int(total) if total is not None else None,
            "progress": round(progress, 4),
            "error": self.error,
        }


class DownloadError(Exception):
    """Raised for user-facing download problems (bad id, unsupported model)."""

    def __init__(self, message: str, status_code: int = 400):
        super().__init__(message)
        self.status_code = status_code


class DownloadManager:
    def __init__(self) -> None:
        self._jobs: dict[str, Job] = {}
        self._lock = threading.RLock()
        registry.set_active_download_provider(self.active_model_ids)

    # ---- queries

    def active_model_ids(self) -> set[str]:
        with self._lock:
            return {j.model_id for j in self._jobs.values() if j.active}

    def list_jobs(self) -> list[dict[str, Any]]:
        self._prune()
        with self._lock:
            jobs = sorted(self._jobs.values(), key=lambda j: j.created_at)
            return [j.to_dict() for j in jobs]

    def get_job(self, job_id: str) -> dict[str, Any] | None:
        with self._lock:
            job = self._jobs.get(job_id)
            return job.to_dict() if job else None

    def _prune(self) -> None:
        cutoff = time.time() - FINISHED_KEEP_SECONDS
        with self._lock:
            finished = sorted((j for j in self._jobs.values()
                               if not j.active and not (j.thread and j.thread.is_alive())),
                              key=lambda j: j.finished_at or j.created_at, reverse=True)
            for index, job in enumerate(finished):
                if index >= MAX_FINISHED_JOBS or (job.finished_at and job.finished_at < cutoff):
                    del self._jobs[job.id]

    # ---- start / cancel

    def start(self, model_id: str) -> dict[str, Any]:
        self._prune()
        model_id = (model_id or "").strip()
        if not registry.valid_repo_id(model_id):
            raise DownloadError(f"'{model_id}' is not a valid Hugging Face model id (expected 'owner/name').")
        with self._lock:
            for job in self._jobs.values():
                if job.model_id == model_id and job.active:
                    return job.to_dict()
            if sum(j.active or bool(j.thread and j.thread.is_alive()) for j in self._jobs.values()) >= MAX_ACTIVE_JOBS:
                raise DownloadError("Up to three model downloads can run at once. Wait for one to finish or cancel it.", 429)
            # A just-cancelled job for this model may still be removing its partial files;
            # the new job waits for it so that cleanup can't delete the fresh download.
            previous = [j.thread for j in self._jobs.values()
                        if j.model_id == model_id and j.thread is not None and j.thread.is_alive()]
            job = Job(model_id=model_id)
            self._jobs[job.id] = job
            job.thread = threading.Thread(target=self._run, args=(job, previous),
                                          name=f"download-{model_id}", daemon=True)
        job.thread.start()
        return job.to_dict()

    def cancel(self, job_id: str) -> dict[str, Any] | None:
        with self._lock:
            job = self._jobs.get(job_id)
            if job is None:
                return None
            if job.active:
                job.cancel_event.set()
                proc = job.process
                if proc is not None and proc.poll() is None:
                    proc.terminate()
                job.status = "cancelled"
                job.finished_at = time.time()
            return job.to_dict()

    def cancel_all(self) -> None:
        with self._lock:
            ids = [j.id for j in self._jobs.values() if j.active]
        for jid in ids:
            self.cancel(jid)

    def cancel_for_model(self, model_id: str, wait: float = 0.0) -> None:
        """Cancel active jobs for a model; optionally wait for their workers to finish
        (child process stopped, partial files removed)."""
        with self._lock:
            jobs = [j for j in self._jobs.values() if j.model_id == model_id]
            ids = [j.id for j in jobs if j.active]
            threads = [j.thread for j in jobs if j.thread is not None]
        for jid in ids:
            self.cancel(jid)
        deadline = time.monotonic() + wait
        for t in threads:
            if t is not threading.current_thread():
                t.join(max(0.0, deadline - time.monotonic()))

    # ---- worker

    def _set(self, job: Job, **fields: Any) -> None:
        with self._lock:
            if job.status == "cancelled":
                return
            for k, v in fields.items():
                setattr(job, k, v)
            if fields.get("status") in {"completed", "failed"}:
                job.finished_at = time.time()

    def _run(self, job: Job, previous: list[threading.Thread] | None = None) -> None:
        model: dict[str, Any] | None = None
        for t in previous or []:
            t.join(timeout=30)
        # Decide up front whether the model was already complete, so a cancel at any
        # point never deletes a working installation.
        # (registry.is_installed() can't be used: it hides models with an active job.)
        stored = registry.stored_metadata(job.model_id)
        entry = registry.cache_entry(job.model_id)
        was_complete = bool(stored.get("complete")) if stored else bool(entry and entry["files"])
        try:
            model = registry.get_model(job.model_id)
            if model is None:
                raise DownloadError(f"Model '{job.model_id}' was not found on Hugging Face (or you're offline).", 404)
            if not model.get("supported"):
                raise DownloadError(model.get("unsupported_reason") or "This model isn't supported by VoiceBox.")
            targets = self._plan(model)
            if job.cancel_event.is_set():
                return
            self._set(job, status="downloading", total_bytes=sum(t.total for t in targets),
                      downloaded_bytes=sum(t.bytes_on_disk() for t in targets))
            registry.save_metadata(model, complete=was_complete)
            self._download(job, targets)
            if job.cancel_event.is_set():
                return
            registry.save_metadata(model, complete=True)
            self._set(job, status="completed", downloaded_bytes=job.total_bytes or job.downloaded_bytes)
            log.info("download complete: %s", job.model_id)
        except Exception as exc:  # noqa: BLE001 - surfaced to the UI
            if job.cancel_event.is_set():
                return
            log.warning("download of %s failed: %s", job.model_id, exc)
            self._set(job, status="failed", error=_friendly_error(exc))
        finally:
            try:
                if job.cancel_event.is_set():
                    self._cleanup_cancelled(job.model_id, was_complete)
                registry.invalidate_installed_cache()
            finally:
                with self._lock:
                    job.process = None
                    job.thread = None

    def _plan(self, model: dict[str, Any]) -> list[_Target]:
        from huggingface_hub import HfApi

        api = HfApi()
        targets = [_resolve_target(api, model["id"], "model", None, model)]
        for repo_id, repo_type, patterns in registry.companions_for(model):
            targets.append(_resolve_target(api, repo_id, repo_type, patterns, None))
        return targets

    def _download(self, job: Job, targets: list[_Target]) -> None:
        spec = [{"repo_id": t.repo_id, "repo_type": t.repo_type, "files": t.files} for t in targets]
        env = dict(os.environ)
        env.setdefault("HF_HOME", str(config.hf_home()))
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        # The Xet transfer backend assembles files outside the blob's `.incomplete` file,
        # which would freeze our on-disk progress; plain HTTP streams into it.
        env.setdefault("HF_HUB_DISABLE_XET", "1")
        cmd = [sys.executable, "-m", "voicebox_backend.downloads", json.dumps(spec)]
        pkg_parent = str(Path(__file__).resolve().parent.parent)
        env["PYTHONPATH"] = pkg_parent + (os.pathsep + env["PYTHONPATH"] if env.get("PYTHONPATH") else "")
        with self._lock:
            if job.cancel_event.is_set():
                return
            proc = subprocess.Popen(cmd, cwd=pkg_parent, env=env, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.PIPE, text=True)
            job.process = proc
        stderr_chunks = deque(maxlen=16)  # retain at most 64K characters, including unterminated lines

        def read_errors():
            while chunk := proc.stderr.read(4096):
                stderr_chunks.append(chunk)

        reader = threading.Thread(target=read_errors, daemon=True)
        reader.start()
        try:
            while proc.poll() is None:
                if job.cancel_event.is_set():
                    proc.terminate()
                    return
                self._set(job, downloaded_bytes=sum(t.bytes_on_disk() for t in targets))
                time.sleep(POLL_INTERVAL)
            reader.join(timeout=2)
            if job.cancel_event.is_set():
                return
            if proc.returncode != 0:
                message = _child_error("".join(stderr_chunks).splitlines()) or f"download process exited with code {proc.returncode}"
                raise RuntimeError(message)
        finally:
            if proc.poll() is None:
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            reader.join(timeout=2)
            proc.stderr.close()
            with self._lock:
                job.process = None

    def _cleanup_cancelled(self, model_id: str, was_complete: bool) -> None:
        """Remove partial files of a cancelled download (keeps previously complete models)."""
        if was_complete:
            registry.save_metadata(registry.get_model(model_id, allow_network=False) or {"id": model_id},
                                   complete=True)
            return
        repo_dir = config.hf_hub_cache() / f"models--{model_id.replace('/', '--')}"
        shutil.rmtree(repo_dir, ignore_errors=True)
        registry.remove_metadata(model_id)

    # ---- delete

    def delete(self, model_id: str) -> int:
        """Delete a model (and orphaned companions) from the cache. Returns freed bytes."""
        self.cancel_for_model(model_id, wait=15.0)
        info = registry.scan_cache()
        if info is None:
            registry.remove_metadata(model_id)
            return 0
        model = registry.get_model(model_id, allow_network=False) or {"id": model_id, "engine": None}

        repos_to_delete = [model_id]
        others = [m for m in registry.installed_models() if m["id"] != model_id]
        for repo_id, repo_type, _ in registry.companions_for(model):
            still_needed = any(any(c[0] == repo_id for c in registry.companions_for(o)) for o in others)
            if not still_needed:
                repos_to_delete.append(repo_id if repo_type == "model" else f"{repo_type}:{repo_id}")

        revisions: list[str] = []
        found = False
        for repo in info.repos:
            key = repo.repo_id if repo.repo_type == "model" else f"{repo.repo_type}:{repo.repo_id}"
            if key in repos_to_delete:
                found = found or key == model_id
                revisions.extend(r.commit_hash for r in repo.revisions)
        freed = 0
        if revisions:
            strategy = info.delete_revisions(*revisions)
            freed = int(strategy.expected_freed_size)
            strategy.execute()
        # Remove leftovers (e.g. orphaned .incomplete blobs) for the primary repo.
        repo_dir = config.hf_hub_cache() / f"models--{model_id.replace('/', '--')}"
        if repo_dir.exists():
            freed += _dir_size(repo_dir)
            shutil.rmtree(repo_dir, ignore_errors=True)
        registry.remove_metadata(model_id)
        registry.invalidate_installed_cache()
        if not found and freed == 0:
            raise DownloadError(f"Model '{model_id}' is not installed.", 404)
        return freed


def _resolve_target(api, repo_id: str, repo_type: str, patterns: list[str] | None,
                    model: dict[str, Any] | None) -> _Target:
    # Without a timeout a stalled connection would leave the job "queued" forever.
    if repo_type == "dataset":
        info = api.dataset_info(repo_id, files_metadata=True, timeout=30)
    else:
        info = api.model_info(repo_id, files_metadata=True, timeout=30)
    siblings = {s.rfilename: s for s in (info.siblings or [])}
    names = list(siblings)
    if patterns:
        files = [f for f in names if any(fnmatch(f, p) for p in patterns)]
    else:
        files = select_files(model or {"id": repo_id, "engine": None}, names)
    if not files:
        raise RuntimeError(f"No downloadable model files found in {repo_id}.")
    if not patterns and not any(f.lower().endswith(_WEIGHT_EXTS) for f in files):
        raise RuntimeError(f"{repo_id} has no PyTorch or safetensors weights, so VoiceBox can't run it.")
    sizes: dict[str, int] = {}
    etags: dict[str, str] = {}
    for f in files:
        s = siblings[f]
        sizes[f] = int(s.size or 0)
        lfs = getattr(s, "lfs", None)
        etag = (lfs.sha256 if lfs is not None else None) or s.blob_id
        if etag:
            etags[f] = etag
    return _Target(repo_id=repo_id, repo_type=repo_type, files=files, sizes=sizes, etags=etags)


def _dir_size(path: Path) -> int:
    total = 0
    for p in path.rglob("*"):
        try:
            if p.is_file() and not p.is_symlink():
                total += p.stat().st_size
        except OSError:
            pass
    return total


_ERROR_PREFIX = "VOICEBOX_DOWNLOAD_ERROR "


def _child_error(lines: list[str]) -> str | None:
    for line in reversed(lines):
        if line.startswith(_ERROR_PREFIX):
            return line[len(_ERROR_PREFIX):].strip()
    tail = [l.strip() for l in lines if l.strip()]
    return tail[-1][:300] if tail else None


def _friendly_error(exc: BaseException) -> str:
    if isinstance(exc, DownloadError):
        return str(exc)
    name = type(exc).__name__
    msg = str(exc)
    low = f"{name} {msg}".lower()
    if "gated" in low or "401" in low or "403" in low:
        return "This model is gated or private on Hugging Face and can't be downloaded without access."
    if "404" in low or "repositorynotfound" in low or "not found" in low:
        return "The model repository was not found on Hugging Face."
    if any(k in low for k in ("connection", "timed out", "timeout", "offline", "resolve host",
                              "name resolution", "network")):
        return "Network error while downloading. Check your internet connection and try again."
    if "no space" in low or "disk" in low:
        return "Not enough disk space to download this model."
    return msg[:300] or name


manager = DownloadManager()


# --------------------------------------------------------------------------- child process entry

def _child_main(spec_json: str) -> int:
    os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
    from huggingface_hub import constants, snapshot_download

    # Smaller write chunks (default 10 MB) make on-disk progress move smoothly.
    constants.DOWNLOAD_CHUNK_SIZE = 1024 * 1024
    try:
        for item in json.loads(spec_json):
            snapshot_download(
                repo_id=item["repo_id"],
                repo_type=item["repo_type"],
                allow_patterns=item["files"],
                max_workers=4,
            )
    except Exception as exc:  # noqa: BLE001 - reported to parent via stderr
        message = _friendly_error(exc).replace("\n", " ")
        print(f"{_ERROR_PREFIX}{message}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(_child_main(sys.argv[1]))
