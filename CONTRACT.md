# VoiceBox — Architecture Contract

Native macOS app (SwiftUI) for local text-to-speech (primary) and speech-to-text.
All inference runs locally through a Python backend (Hugging Face `transformers` + a few
dedicated packages), which the Swift app spawns and talks to over HTTP on localhost.

Every agent MUST conform to this contract. If you must deviate, update this file in the same change.

## Repository layout

```
voiceBox/
  CONTRACT.md
  README.md
  Package.swift                      # SwiftPM, macOS 14+, executable target "VoiceBox"
  Sources/VoiceBox/
    App/            VoiceBoxApp.swift, AppState.swift, RootView.swift (NavigationSplitView shell)
    Core/           APIClient.swift, APIModels.swift, BackendManager.swift, AudioPlayer.swift,
                    AudioRecorder.swift, HistoryStore.swift, Settings.swift
    Design/         Theme.swift, Components.swift (shared buttons, cards, empty states, WaveformView)
    Features/Speak/        SpeakView.swift (+ helpers)
    Features/Transcribe/   TranscribeView.swift (+ helpers)
    Features/Models/       ModelsView.swift (+ helpers)
    Features/History/      HistoryView.swift
    Features/Settings/     SettingsView.swift
    Features/Onboarding/   SetupView.swift (first-run backend environment install)
  Resources/        Info.plist, AppIcon assets (optional)
  backend/
    voicebox_backend/
      __init__.py
      server.py        # FastAPI app + uvicorn entry: python -m voicebox_backend.server --port N
      config.py        # paths, env
      registry.py      # curated models, support detection, HF catalog search
      downloads.py     # download jobs w/ progress, delete, disk usage
      engines/
        __init__.py    # get_engine(model_id) -> Engine; engine cache/unload
        base.py        # TTSEngine / STTEngine protocols
        kokoro_engine.py
        transformers_tts.py   # VITS/MMS, SpeechT5, Bark, generic text-to-speech pipeline
        whisper_engine.py     # transformers ASR pipeline
    requirements.txt
    setup_env.sh       # creates venv with Python 3.12 (via uv), installs requirements
    tests/             # pytest smoke tests
  scripts/
    build_app.sh       # swift build -c release -> build/VoiceBox.app (Info.plist, backend copied into Resources, ad-hoc codesign)
    run_dev.sh
```

## Runtime paths

- App support dir: `~/Library/Application Support/VoiceBox/`
  - `venv/` — Python 3.12 virtualenv for the backend
  - `hf-cache/` — set as `HF_HOME` for the backend (all model weights live here)
  - `history/` — generated audio files (`<uuid>.wav`) + `history.json`
  - `backend.log`
- Backend source: in the app bundle at `VoiceBox.app/Contents/Resources/backend/`; in dev, `<repo>/backend/`.
  The Swift app locates it by: env `VOICEBOX_BACKEND_DIR` → bundle Resources/backend → walk up from executable to find `backend/voicebox_backend`.
- Python: `<appsupport>/venv/bin/python`. If missing, app shows SetupView which runs `backend/setup_env.sh <venv_path>` and streams its stdout.

## Backend process

- Launch: `<venv>/bin/python -m voicebox_backend.server --port <port>` with cwd = backend dir,
  env `HF_HOME=<appsupport>/hf-cache`, `PYTORCH_ENABLE_MPS_FALLBACK=1`, `TOKENIZERS_PARALLELISM=false`.
- Port: app picks a free port (default try 47860). Backend prints `VOICEBOX_READY port=<port>` to stdout once listening.
- Binds 127.0.0.1 only. Swift polls `GET /health` until 200 (timeout 60s).
- Device: use `mps` when available, else `cpu`. Fall back to cpu on errors for models that don't support mps.

## HTTP API (JSON, snake_case keys)

Error shape for any non-2xx: `{"detail": "human readable message"}`.

### `GET /health`
`{"status":"ok","version":"0.1.0","device":"mps","python":"3.12.x","torch":"2.x"}`

### Model object (used everywhere)
```json
{
  "id": "hexgrad/Kokoro-82M",          // HF repo id; primary key
  "name": "Kokoro",                     // display name
  "task": "tts",                        // "tts" | "stt"
  "engine": "kokoro",                   // "kokoro" | "vits" | "speecht5" | "bark" | "transformers-tts" | "whisper" | null
  "supported": true,                    // can this app run it
  "unsupported_reason": null,           // string when supported=false
  "installed": true,
  "size_bytes": 327000000,              // on-disk if installed else estimated (may be null)
  "description": "Fast, high quality 82M TTS with many voices",
  "languages": ["en"],
  "downloads": 123456,                  // HF downloads (may be null)
  "likes": 1234,                        // may be null
  "curated": true,                      // part of built-in recommended set
  "recommended": true,                  // default model for its task
  "has_voices": true                    // GET /models/{id}/voices returns non-empty
}
```

### `GET /models/installed` → `{"models":[Model]}`
### `GET /models/curated` → `{"models":[Model]}` (installed flag filled in)
### `GET /models/catalog?task=tts|stt&search=<q>&limit=50&supported_only=false&sort=downloads|likes|trending`
Searches the Hugging Face Hub (`huggingface_hub.HfApi.list_models`, pipeline_tag `text-to-speech` or
`automatic-speech-recognition`), annotates each with support detection. → `{"models":[Model]}`.
Must degrade gracefully offline (return curated + installed with `"offline": true` at top level).

### Support detection rules (registry.py)
- `kokoro`: repo id contains "kokoro" (hexgrad/Kokoro-82M) → engine `kokoro`.
- `vits`: config `model_type == "vits"` (facebook/mms-tts-*, kakao-enterprise/vits-*) → engine `vits`.
- `speecht5`: `model_type == "speecht5"` with TTS head → engine `speecht5` (uses `microsoft/speecht5_hifigan` vocoder + speaker embeddings).
- `bark`: `model_type == "bark"` (suno/bark-small, suno/bark) → engine `bark`.
- Other text-to-speech repos with `library_name == "transformers"` → engine `transformers-tts` (best effort via `pipeline("text-to-speech")`), supported=true but description notes "experimental".
- `whisper`: `model_type == "whisper"` or id contains "whisper" with transformers weights → engine `whisper`. Other ASR transformers models (wav2vec2 CTC etc.) → engine `whisper` is NOT used; use engine `transformers-asr` via `pipeline("automatic-speech-recognition")`.
- Anything else (GGUF, ONNX-only, coqui `TTS` lib, non-transformers libraries without a dedicated engine, gated) → supported=false with reason.
- Detection from catalog listings should use cheap metadata (tags, library_name, pipeline_tag, model id) — do NOT fetch config.json per catalog row.

### Curated defaults
TTS: `hexgrad/Kokoro-82M` (recommended), `facebook/mms-tts-eng`, `microsoft/speecht5_tts`, `suno/bark-small`, `kakao-enterprise/vits-ljs`.
STT: `openai/whisper-small` (recommended), `openai/whisper-tiny`, `openai/whisper-base`, `openai/whisper-large-v3-turbo`, `distil-whisper/distil-large-v3`.

### `GET /models/{id}/voices` (id is URL path, may contain "/", route as `{model_id:path}`)
→ `{"voices":[{"id":"af_heart","name":"Heart","language":"en-us","gender":"female"}], "default":"af_heart"}`
Empty list when the model has a single voice. Bark: its preset speakers (`v2/en_speaker_0..9`). SpeechT5: a handful of built-in speaker embeddings.

### Downloads
- `POST /models/download` body `{"model_id":"..."}` → `{"job": Job}` (idempotent: returns existing active job)
- `GET /downloads` → `{"jobs":[Job]}` (active + recently finished)
- `GET /downloads/{job_id}` → `{"job": Job}`
- `DELETE /downloads/{job_id}` → cancels → `{"job": Job}`
- Job: `{"id":"uuid","model_id":"...","status":"queued|downloading|completed|failed|cancelled","downloaded_bytes":0,"total_bytes":123,"progress":0.42,"error":null}`
- Kokoro download also fetches its default voice files. SpeechT5 download also fetches `microsoft/speecht5_hifigan` and speaker embeddings.
- Swift polls `GET /downloads` every 0.5s while any job is active.

### `DELETE /models/{model_id:path}` → `{"deleted":true,"freed_bytes":123}`  (unloads the engine first; removes from HF cache)
### `GET /storage` → `{"total_bytes":..., "cache_dir":"...", "models":[{"id":"...","size_bytes":...}], "disk_free_bytes":...}`

### `POST /tts`
Body: `{"model_id":"hexgrad/Kokoro-82M","text":"Hello","voice":"af_heart","speed":1.0,"language":null}`
→ `audio/wav` bytes (16-bit PCM mono). Headers: `X-Sample-Rate`, `X-Duration-Seconds`, `X-Generation-Seconds`.
Model must be installed (409 otherwise). First call loads the model (may take time). Long text is chunked by sentence and concatenated.

### `POST /stt` (multipart/form-data)
Fields: `file` (audio: wav/mp3/m4a/flac/ogg), `model_id`, optional `language`, optional `timestamps` ("true"/"false"), optional `task` ("transcribe"|"translate").
→ `{"text":"...","language":"en","duration_seconds":12.3,"generation_seconds":1.2,"segments":[{"start":0.0,"end":2.5,"text":"..."}]}`
Audio decode: use `soundfile`/`librosa` (librosa handles m4a/mp3 via audioread/ffmpeg if present); Swift side converts recordings to 16 kHz mono WAV before upload so it always works.

### `POST /models/{model_id:path}/unload` → `{"unloaded":true}`
### `POST /shutdown` → graceful exit.

### Backend implementation notes
- `GET /models/catalog` always includes a top-level `"offline": true|false`.
- `POST /shutdown` → `{"shutting_down":true}`, then the process exits.
- `<appsupport>/models.json` stores metadata of downloaded models (`complete` flag); repos with an incomplete entry are not reported as installed.
- Env overrides: `VOICEBOX_APP_SUPPORT` (app support dir), `VOICEBOX_DEVICE` (force cpu/mps).
- Downloads run in a child process (`python -m voicebox_backend.downloads`) with Xet disabled so progress is measurable and cancel is instant.
- `setup_env.sh` also installs spaCy `en_core_web_sm` (needed by Kokoro English G2P) and `pip`.
- `VOICEBOX_PARENT_PID` (set by the app): the server polls it every second and exits if the app died, so a crashed/force-quit app never leaves an orphan backend.
- Catalog detection marks `mlx-community/*`, `onnx-community/*`, `Xenova/*` and `*-mlx`/`*-onnx` repos unsupported even if they carry `transformers` tags; downloads fail fast if a repo has no `.safetensors`/`.bin`/`.pth` weights.
- Generic engines are restricted to architectures they can run: `transformers-tts` only for `musicgen*` model types, `transformers-asr` only for CTC/seq2seq types listed in `registry.PIPELINE_ASR_TYPES`; other architectures (qwen3_asr, parler_tts, vibevoice, llama-based TTS, ...) and `custom_code` repos are unsupported. The catalog listing expands `config` (same request, no per-row fetch) to get `model_type`.
- All model loads/forward passes run under one process-wide `engines.base.DEVICE_LOCK` (concurrent Metal encoding aborts the process). `/tts` and `/stt` re-check `installed` under the model lock and return 409 if the model was deleted meanwhile.
- `/stt` decodes formats libsndfile can't read (m4a/aac/alac/caf) with macOS `/usr/bin/afconvert`, falling back to `ffmpeg` if present. `/tts` returns 400 if the model produced only silence (e.g. emoji, or a script the MMS voice can't pronounce).
- `GET /models/catalog` falls back to offline after ~12s when the Hub doesn't respond.

## Swift side

- Swift 6 toolchain, language mode 5 (`swiftLanguageModes: [.v5]`) to avoid strict concurrency friction. Platform `.macOS(.v14)`. No third-party Swift packages.
- Build with `swift build` (only Command Line Tools available, NO Xcode, no xcodebuild, no .xcodeproj). Verify every Swift change compiles with `swift build`.
- `APIModels.swift` mirrors the JSON above as `Codable` structs with `JSONDecoder.keyDecodingStrategy = .convertFromSnakeCase`:
  `ModelInfo, VoiceInfo, VoicesResponse, DownloadJob, StorageInfo, HealthInfo, TranscriptionResult, Segment, TTSResult(audioURL, sampleRate, duration, generationSeconds)`.
- `APIClient` (actor or final class, async/await, URLSession): methods
  `health()`, `installedModels()`, `curatedModels()`, `catalog(task:search:limit:supportedOnly:sort:)`,
  `voices(modelID:)`, `startDownload(modelID:)`, `downloads()`, `cancelDownload(jobID:)`, `deleteModel(modelID:)`,
  `storage()`, `synthesize(modelID:text:voice:speed:language:) -> TTSResult` (writes wav into history dir),
  `transcribe(fileURL:modelID:language:timestamps:task:) -> TranscriptionResult`, `unload(modelID:)`.
  Model ids containing "/" go in the path verbatim (not percent-encoded slash).
- `AppState` (`@MainActor final class ObservableObject` or `@Observable`): backend status enum
  (`.notInstalled, .installing(log), .starting, .ready, .failed(String)`), installed models, curated models,
  active downloads (polling), selected TTS/STT model ids (persisted in UserDefaults), refresh methods,
  `download(model)`, `delete(model)`. Features observe AppState via `@EnvironmentObject`.
- Navigation: `NavigationSplitView` sidebar sections: **Speak** (default), **Transcribe**, **Models**, **History**; Settings via the standard `Settings {}` scene (⌘,).
- Design: clean, minimal, native. System fonts, SF Symbols, `.regularMaterial` backgrounds, accent color, generous spacing, subtle animations, empty states that tell the user what to do, keyboard shortcuts (⌘↩ generate, Space play/pause, ⌘R record).

### Swift implementation notes (as built)
- `BackendStatus` additionally has `.stopped` (installed but not running). It lives in `BackendManager.swift`; `AppState.backendStatus` mirrors `BackendManager.status`.
- Toolchain: macOS 27 SDK declares SwiftUI `@State`/`@Entry` as macros whose plugin ships only with Xcode. `Package.swift` adds `-plugin-path` to Xcode's `libSwiftUIMacros.dylib` when present; otherwise build with `SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk swift build`.
- `Resources/Info.plist` is embedded into the dev binary via `-sectcreate __TEXT __info_plist`.
- The app turns SIGTERM/SIGINT into `NSApp.terminate` so the backend is stopped via `willTerminate`; `TranscribeSession.activate()` is called at launch.
- Packaging extras: `scripts/toolchain.sh`, `scripts/make_icon.swift`, `Resources/VoiceBox.entitlements`, `Makefile`.
- Menu commands broadcast `Notification.Name.voiceBoxPrimaryAction` (⌘↩), `.voiceBoxToggleRecording` (⌘R), `.voiceBoxOpenAudioFile` (⌘O); feature views subscribe with `.onReceive`. Space is not a menu shortcut (it would break typing) — views handle it with `.onKeyPress(.space)`.
