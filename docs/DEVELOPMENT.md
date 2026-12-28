# Developing VoiceBox

A SwiftUI app that talks to a local Python service. For the full API, see [`CONTRACT.md`](../CONTRACT.md).

## Requirements

- macOS 14 or later on Apple silicon
- Swift 6 toolchain: Command Line Tools are enough (`xcode-select --install`); Xcode is optional
- Python 3.12, which the setup script fetches with [uv](https://github.com/astral-sh/uv) if needed

## Commands

| Command             | What it does                                                          |
| ------------------- | --------------------------------------------------------------------- |
| `make build`        | Debug build of the Swift app (`swift build`)                          |
| `make app`          | Release `build/VoiceBox.app`: icon, backend sources, ad-hoc signature |
| `make open`         | `make app`, then open the bundle                                      |
| `make run`          | Debug build + run against `./backend` (`scripts/run_dev.sh`)          |
| `make dev-env`      | Create `.venv-dev` (Python 3.12) for backend development              |
| `make test-backend` | Run the backend test suite (fast tests; no network)                   |
| `make test-service` | Check app/background service transitions with isolated storage; no login registration |
| `make test-memory` | Repeated session deallocation, cancellation, editor teardown and waveform peak-RSS checks |
| `scripts/test_workspace.sh` | Logic checks for the workspace UI; no service, models or microphone |
| `scripts/test_setup.sh` | Check interrupted reinstall and automatic repair in temporary storage (downloads dependencies on a cold cache) |
| `make clean`        | Remove `.build/`, `build/` and Python caches                          |

## Toolchain note (macOS 27 SDK)

The macOS 27 SDK implements SwiftUI's `@State` as a macro whose compiler plugin ships only with
Xcode. `Package.swift` uses Xcode's plugin when `/Applications/Xcode.app` exists; otherwise the
scripts and Makefile automatically build against the Command Line Tools' macOS 26 SDK
(`SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk`). If you call `swift build`
directly without Xcode, set that `SDKROOT` yourself.

## Architecture

```
┌──────────────────────────── VoiceBox.app (SwiftUI) ─────────────────────────────┐
│                                                                                  │
│  Features: Speak · Transcribe · Models · Downloads · Settings · Onboarding       │
│        │                                                                         │
│  AppState ── APIClient (URLSession, async/await) ──────────────┐                 │
│        │                                                       │ HTTP + JSON     │
│  BackendManager ── spawns / monitors / restarts ──┐            │ 127.0.0.1:<port>│
│  AudioPlayer · AudioRecorder · HistoryStore       │            │                 │
└───────────────────────────────────────────────────┼────────────┼─────────────────┘
                                                    ▼            ▼
┌──────────────── Python backend (venv, Python 3.12) ─────────────────────────────┐
│  server.py      FastAPI: /health /models/* /downloads /tts /stt /storage        │
│  registry.py    curated models, Hub catalog search, support detection           │
│  downloads.py   download jobs (child process) with progress, cancel, delete     │
│  engines/       kokoro · vits · speecht5 · bark · transformers-tts              │
│                 whisper · transformers-asr     (LRU cache, max 2 loaded)        │
└──────────────────────────────────────┬──────────────────────────────────────────┘
                                       ▼
          ~/Library/Application Support/VoiceBox/
            venv/  hf-cache/ (HF_HOME, all weights)  history/  models.json  backend.log
```

- The app launches `venv/bin/python -m voicebox_backend.server --port 0`. The OS assigns
  a free port on `127.0.0.1`. With login startup enabled macOS launches the service instead.
  Both modes publish `service.json` with the port, PID and instance ID. The app verifies the
  identity against `GET /health` and checks the PID for processes it starts.
  A process-lifetime file lock prevents the login agent and app from running duplicate services.
- The backend sources live in `VoiceBox.app/Contents/Resources/backend` (or `./backend` in
  development; override with `VOICEBOX_BACKEND_DIR`). The Python environment is created at first launch,
  not bundled, which keeps the app at a few MB.
- The full HTTP API and JSON shapes are specified in [`CONTRACT.md`](../CONTRACT.md).

## Background service and memory

To have the **Local LLM Service** ready before opening VoiceBox, enable **Settings → General →
Start Local LLM Service at login** in the built `VoiceBox.app` (`make app`). macOS runs the bundled
per-user LaunchAgent without opening a window. If macOS requests background permission, use the
Login Items Settings button shown in VoiceBox. The service keeps running after the app quits;
opening the app reconnects to it. Models still load on first use.

**Stop Service** stops it without disabling login startup. **Start Service**, **Restart Service**,
reopening VoiceBox, or the next login starts it again. Turning the login option
off removes the agent and returns to starting/stopping the service with the app. Login startup is
off by default; the unbundled `swift run` development build continues to use an app-owned process.

Session teardown cancels pending conversion/waveform work, removes notification observers and
closes networking and audio resources. Waveforms are computed in fixed-size buffers. Catalog,
voice and metadata caches are bounded; the service intentionally retains up to two loaded models
for reuse. Model downloads are limited to three concurrent workers. Run `make test-memory` for
lifecycle and peak-memory regressions, or `VOICEBOX_CHECK_LEAKS=1 make test-memory` to add a native
macOS leak scan of the disposable test executable.

## Supported model families

| Task | Engine             | Models (examples)                                                   | Notes                                       |
| ---- | ------------------ | ------------------------------------------------------------------- | ------------------------------------------- |
| TTS  | `kokoro`           | `hexgrad/Kokoro-82M` (**default**)                                  | 54 voices, fast, high quality               |
| TTS  | `vits`             | `facebook/mms-tts-*` (1,100+ languages), `kakao-enterprise/vits-ljs` | single voice per model, very fast           |
| TTS  | `speecht5`         | `microsoft/speecht5_tts`                                            | HiFi-GAN vocoder + 7 speaker embeddings     |
| TTS  | `bark`             | `suno/bark-small`, `suno/bark`                                      | expressive, 130 speaker presets, slow       |
| TTS  | `transformers-tts` | other `transformers` text-to-speech repos                           | experimental, via `pipeline("text-to-speech")` |
| STT  | `whisper`          | `openai/whisper-{tiny,base,small,large-v3-turbo}`, `distil-whisper/*` | `whisper-small` is the default; auto language detection |
| STT  | `transformers-asr` | wav2vec2 / other CTC & seq2seq ASR repos                             | via `pipeline("automatic-speech-recognition")` |

The catalog filters by task and supported architecture. Paste an exact Hub model ID or model link
to check a repo directly, including repos missing from the task listing. VoiceBox reports a reason for
unsupported formats and architectures. GGUF, ONNX-only and MLX-only weights, gated models, repos that
require remote code, and libraries without an engine (such as Coqui XTTS) are excluded.

Parakeet CTC needs the optional `librosa` package for its mel filters. VoiceBox checks for it
at service startup. Older environments with this package retain support. A fresh setup or
reinstall leaves it out to save space. Previously downloaded weights stay on disk.

## Runtime storage

A fresh installation uses about 1 GB for the Python environment and bytecode cache, plus the chosen
models and saved takes. Shared uv downloads and managed Python installations are separate. The service
uses SoXR for high-quality resampling and a PyTorch phase vocoder when an engine lacks native speed
control. Existing environments continue to work. To remove dependencies from older versions, use
Settings → Local LLM Service → Reinstall Service in the updated app. This replaces the environment
and its bytecode cache while keeping models and history. Older builds that depend on librosa need
their original runtime.

## Adding a new engine

1. **Implement it** in `backend/voicebox_backend/engines/` by subclassing `TTSEngine` or `STTEngine`
   from `engines/base.py`:
   - `load()` — load weights onto `self.device` (`mps` or `cpu`).
   - TTS: `synthesize(text, voice=None, speed=1.0, language=None) -> (float32 mono ndarray, sample_rate)`;
     override `voices()` / `default_voice()` for multi-speaker models.
   - STT: `transcribe(audio, sample_rate, language=None, timestamps=False, task="transcribe") -> {"text", "language", "segments"}`.
   - Wrap inference in `self._run_with_fallback(...)` to get automatic CPU fallback on MPS errors.
2. **Register it** in `engines/__init__.py`: add the name to `TTS_ENGINES` / `STT_ENGINES`, return the
   class from `_engine_factory`, and (if it has voices) handle it in `list_voices` without loading weights.
3. **Detect it** in `registry.py`'s `detect_support()` from cheap Hub metadata (`model_type`, tags,
   `library_name`, repo id) — never fetch per-row config files for catalog listings.
4. **Download the right files**: if it needs companion repos (vocoders, speaker embeddings) add them to
   `ENGINE_COMPANIONS`; tweak `downloads.select_files()` if only a subset of the repo is needed.
5. Optionally add it to the curated list in `registry.py`, add any new dependency to
   `backend/requirements.txt`, and add a test in `backend/tests/`.

The Swift app needs no changes: models, voices and support status all come from the API.

## Development

```bash
make dev-env                         # .venv-dev with Python 3.12
make test-backend                    # pytest (stubbed engines, no network)
cd backend && ../.venv-dev/bin/python -m pytest -m slow -s tests/test_engines.py   # real models (downloads)

# Run the backend on its own
cd backend && HF_HOME=../.hf-dev ../.venv-dev/bin/python -m voicebox_backend.server --port 47860
curl localhost:47860/health
```

Useful environment variables: `VOICEBOX_BACKEND_DIR` (backend sources used by the app),
`VOICEBOX_DEVICE=cpu|mps` (force a device), `VOICEBOX_APP_SUPPORT` (backend data dir, when running
the server by hand).

Logs: `~/Library/Application Support/VoiceBox/backend.log`. To reset everything, quit the app and
delete `~/Library/Application Support/VoiceBox`.

### Repository layout

```
Package.swift            SwiftPM executable target "VoiceBox" (macOS 14+)
Sources/VoiceBox/        App/ Core/ Design/ Features/
Sources/VoiceBoxService/ Background service launched at login
Tests/                   Swift service, memory and workspace checks
Resources/               Info.plist, entitlements, login service files
backend/                 Python backend (voicebox_backend/, requirements.txt, setup_env.sh, tests/)
scripts/                 build_app.sh, run_dev.sh, test_*.sh, make_icon.swift, toolchain.sh
docs/                    This guide and the README media
CONTRACT.md              Architecture & API contract
```

## Distribution

`make app` produces an ad-hoc-signed bundle that runs on the Mac that built it. To share it, sign with a
Developer ID and notarize:

```bash
scripts/build_app.sh --sign "Developer ID Application: …" --notarize <notarytool-profile>
```

Run `scripts/build_app.sh --help` for how to save the notarytool profile.
