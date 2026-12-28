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
    App/            VoiceBoxApp.swift, AppState.swift, RootView.swift (editor-style shell: title bar with task
                    tabs + Downloads button, full-bleed content, status bar), WindowChrome.swift
    Core/           APIClient.swift, APIModels.swift, BackendManager.swift, AudioPlayer.swift,
                    AudioRecorder.swift, HistoryStore.swift, Settings.swift, ServiceMemory.swift
    Design/         Theme.swift (Surface/Dense tokens), Styles.swift (CompactButtonStyle, ToolbarIconButtonStyle,
                    TaskTabs, CompactTextFieldStyle, Hairline), Components.swift (banners, badges, WaveformView)
    Features/Speak/        SpeakView.swift (+ helpers)
    Features/Transcribe/   TranscribeView.swift (+ helpers)
    Features/Workspace/    ModelChip.swift (LM Studio-style model selector + picker popover)
    Features/Models/       ModelBrowserSheet.swift, ModelCatalogBrowser.swift
    Features/Downloads/    DownloadsPopover.swift (title-bar Downloads button + popover)
    Features/Settings/     SettingsView.swift
    Features/Onboarding/   SetupView.swift (first-run backend environment install),
                           StarterModelsView.swift (one-time "download starter models": Kokoro + Whisper Tiny)
  Resources/        Info.plist, AppIcon assets (optional)
  backend/
    voicebox_backend/
      __init__.py
      server.py        # FastAPI app + uvicorn entry: python -m voicebox_backend.server --port N
      config.py        # paths, env
      registry.py      # curated models, support detection, HF catalog search
      downloads.py     # download jobs w/ progress, delete, disk usage
      params.py        # capability schema helpers: parameter builders, validation, seeding (no torch)
      engines/
        __init__.py    # get_engine(model_id) -> Engine; engine cache/unload
        base.py        # TTSEngine / STTEngine protocols
        kokoro_engine.py
        transformers_tts.py   # VITS/MMS, SpeechT5, Bark, generic text-to-speech pipeline
        whisper_engine.py     # transformers ASR pipeline
        # each engine module also holds its capability descriptor (`*capabilities()`), see below
    requirements.txt      # runtime only (installed into the app's venv)
    requirements-dev.txt  # + pytest/httpx; used by `make dev-env` / `make test-backend`
    setup_env.sh       # creates venv with Python 3.12 (via uv), installs requirements
    tests/             # pytest smoke tests
  scripts/
    build_app.sh       # swift build -c release -> build/VoiceBox.app (Info.plist, backend copied into Resources, ad-hoc codesign)
    run_dev.sh
```

## Runtime paths

- App support dir: `~/Library/Application Support/VoiceBox/`
  - `venv/` — Python 3.12 virtualenv for the backend
  - `.setup-incomplete` — blocks foreground and login startup until setup succeeds. The app offers Resume.
  - `.venv-removing/` — retired environment, cleaned on the next setup if interrupted
  - `hf-cache/` — set as `HF_HOME` for the backend (all model weights live here)
  - `history/` — generated audio files (`<uuid>.wav`) + `history.json`
  - `backend.log`
  - `service.json` — discovery: port, PID, instance ID, and background flag; removed on clean shutdown
  - `service.lock` — advisory process-lifetime lock for one service per app support directory
  - `service-settings.json` — optional login-service Hugging Face token, with permissions `0600`
- Backend source: in the app bundle at `VoiceBox.app/Contents/Resources/backend/`; in dev, `<repo>/backend/`.
  The Swift app locates it by: env `VOICEBOX_BACKEND_DIR` → bundle Resources/backend → walk up from executable to find `backend/voicebox_backend`.
- Python: `<appsupport>/venv/bin/python`. If missing or setup is incomplete, the app shows SetupView which runs `backend/setup_env.sh <venv_path> [--reinstall]` and streams its stdout.

## Backend process

- Launch: `<venv>/bin/python -m voicebox_backend.server --port <port>` with cwd = backend dir,
  env `HF_HOME=<appsupport>/hf-cache`, `PYTORCH_ENABLE_MPS_FALLBACK=1`, `TOKENIZERS_PARALLELISM=false`.
- Port: app passes `--port 0` for OS assignment and verifies `service.json` against the child PID and `/health`. Backend prints `VOICEBOX_READY port=<port>` to stdout once listening.
- Binds 127.0.0.1 only. Swift polls `GET /health` until 200 (timeout 60s).
- Optional login startup uses `SMAppService.agent(plistName:)` and the bundled
  `Contents/Library/LaunchAgents/com.voicebox.local-service.plist`. Its `BundleProgram` is
  the signed `Contents/MacOS/VoiceBoxService` helper, which runs `Resources/run_service.sh` and
  execs the existing private Python with `--port 0`
  and `VOICEBOX_BACKGROUND_SERVICE=1`, without the app-parent watchdog. The app verifies
  `service.json.instance_id` against `/health.instance_id` before adopting the service.
  App quit leaves the login service alive. Explicit Stop shuts it down until Start/Restart,
  reopening the app, or the next login. Disabling login startup unregisters the agent and restores app-owned operation.
  Login startup is off by default and requires the signed `.app` bundle; `swift run` remains supported.
- Device: use `mps` when available, else `cpu`. Fall back to cpu on errors for models that don't support mps.

## HTTP API (JSON, snake_case keys)

Error shape for any non-2xx: `{"detail": "human readable message"}`.

### `GET /health`
`{"status":"ok","version":"0.1.0","device":"mps","python":"3.12.x","torch":"2.x","instance_id":"<process-uuid>","background":false}`
Never imports torch: `torch` is the installed package version, and `device` is the real probe once a model
load ran it, else `mps` on Apple silicon with torch installed (`cpu` otherwise; `VOICEBOX_DEVICE` overrides).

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
### `GET /models/catalog?task=tts|stt&search=<q>&limit=50&supported_only=false&sort=downloads|likes|trending&cursor=<token>`
Server-side, cursor-paged search of the Hugging Face Hub (`huggingface_hub.HfApi.list_models`, pipeline_tag
`text-to-speech` or `automatic-speech-recognition`, no total cap), each row annotated with support detection.
→ `{"models":[Model], "next_cursor":"<token>"|null, "offline":bool}`.
- On the first page a full `owner/name` query checks that repo directly. A match returns one model,
  or an empty list with an optional `notice` describing incompatibility or a task mismatch. An unresolved
  ID falls back to substring search. The app extracts the repo ID from Hugging Face links.
- `limit` is the page size (1–200). Pass `next_cursor` back as `cursor` (with the same task/search/sort/
  supported_only) for the next page; `next_cursor` is null only when the Hub has no more results.
- The server keeps one lazily consumed Hub iterator per query (the Hub paginates via Link headers) and pulls
  until the page is filled with matches or the Hub is exhausted. Cursors are `<query id>:<offset>`; an expired or
  failed query is re-derived by replaying the listing to that offset. Invalid cursor → 400.
- `supported_only=true` asks the Hub for `filter=transformers` repos (GGUF/MLX/ONNX/Coqui would be dropped
  anyway) and returns only `supported` models of the task; the official Kokoro repos (not tagged transformers)
  lead the first page when they match the search.
- Per-request deadline (`_CATALOG_TIMEOUT`, 12s): a partial page is returned with a `next_cursor` to continue.
- Offline: the first page returns curated + installed (filtered by task/search/supported_only) with
  `"offline": true` and `next_cursor: null`; a later page returns `[]`, `"offline": true` and the same cursor.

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

### `GET /models/{model_id:path}/capabilities?voice=<id>&language=<code>`
What the model's engine really honours, resolved for that model, voice and language (both optional).
Cheap: no weights load and torch/transformers are never imported (only small cached JSON files such as
`config.json` / `generation_config.json` / `tokenizer_config.json` are read to fill in defaults). Works for
installed and not-yet-installed models (an uncurated, never-seen id is looked up on the Hub once, cached).
Unknown model → 404 `"Unknown model '<id>'."`; known but unsupported → 422 `"<Name> isn't supported: <reason>"`.
```json
{
  "model_id": "hexgrad/Kokoro-82M", "engine": "kokoro", "task": "tts",
  "parameters": [
    {"id": "speed", "label": "Speed", "type": "float", "min": 0.5, "max": 2.0, "step": 0.05, "default": 1.0,
     "group": "basic", "unit": "×", "help": "Speaking rate. ..."},
    {"id": "seed", "label": "Seed", "type": "int", "min": 0, "max": 2147483647, "default": null,
     "nullable": true, "group": "advanced", "help": "..."},
    {"id": "timestamps", "label": "Timestamps", "type": "enum", "default": "none", "group": "basic",
     "options": [{"value": "none", "label": "Off"}, {"value": "segment", "label": "Segments"}, {"value": "word", "label": "Words"}]},
    {"id": "initial_prompt", "label": "Vocabulary hint", "type": "string", "default": null, "nullable": true,
     "max_length": 400, "group": "advanced", "help": "..."}
  ],
  "samples": [{"id": "welcome", "title": "Welcome", "symbol": "hand.wave", "text": "..."}]
}
```
- `type`: `float | int | bool | enum | string`; `group`: `basic` (inline in the control strip) or `advanced`
  (Options popover). Optional keys: `min`, `max`, `step`, `unit`, `nullable`, `options` (enum), `max_length`
  (string), `requires_reload` (bool; none of today's engines need it). `null` default = "automatic/unset".
- Voice and language keep their own endpoints/fields and never appear in `parameters`.
- `samples` may be empty (STT, non-English MMS). `samples[0]` (id `welcome` for speech engines) is the starter
  passage for the editor. There is no input guide: the app links each model's Hugging Face model card instead
  (⋯ → View Model Card in the model menu, the Downloads list and the model browser).
- Per engine (all verified against the installed kokoro 0.9.4 / misaki 0.9.4 / transformers 4.57):

| engine | parameters | input the engine honours (documented here, not sent) |
|---|---|---|
| kokoro | speed | English voices (`a*`, `b*`): `[word](/phonemes/)`, stress `(+1)(+2)(-1)(-2)`, punctuation. `b*` voices get British phonemes. Other languages: plain text, native-language samples; ja/zh voices fail with a clear error when their G2P packages are missing |
| vits | speed (native `speaking_rate`), noise_scale "Expressiveness", noise_scale_duration "Rhythm variation" (defaults from the model's config, 0.667/0.8), seed | MMS (tokenizer `normalize`, no phonemizer): plain letters, punctuation/digits dropped; phonemizing VITS (vits-ljs): punctuation shapes intonation |
| speecht5 | speed (time-stretch), seed (its prenet dropout is always on) | plain English |
| bark | speed (time-stretch), text_temperature → `semantic_temperature`, waveform_temperature → `coarse_temperature` (defaults from generation_config, 0.7), seed | `[laughter] [laughs] [sighs] [music] [gasps] [clears throat]`, `...`/`—` hesitation, `♪` lyrics, CAPS emphasis |
| transformers-tts (MusicGen) | duration s → `max_new_tokens` (50/s, default from generation_config, 30), guidance_scale (3.0), temperature (1.0), seed | music description |
| whisper | timestamps none/segment/word (word only when alignment heads exist), num_beams 1–5, initial_prompt → `prompt_ids` (`get_prompt_ids`, last 223 tokens), temperature 0–1 (> 0 samples and disables beams) | none |
| transformers-asr | timestamps none/segment/word for CTC (none for seq2seq types) | none |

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
Body: `{"model_id":"hexgrad/Kokoro-82M","text":"Hello","voice":"af_heart","speed":1.0,"language":null,"params":{"seed":42}}`
→ `audio/wav` bytes (16-bit PCM mono). Headers: `X-Sample-Rate`, `X-Duration-Seconds`, `X-Generation-Seconds`.
Model must be installed (409 otherwise). First call loads the model (may take time). Long text is chunked by sentence and concatenated.
`params` (optional object) holds settings from the model's capability `parameters`; send only non-default values.
It is validated before the model loads: unknown key → 422 `"Unknown setting 'x' for <Model name>."`; wrong type or
out of range → 422 in plain words (e.g. `"Expressiveness must be between 0 and 1.5."`, `"Seed must be a whole number."`);
not an object → 422 `"Settings must be a JSON object."`. Numeric strings are coerced, integral floats are accepted for
`int`, `null` means default. `params.speed` wins over the top-level `speed`, which keeps working on its own.
A `seed` makes stochastic engines (VITS, SpeechT5, Bark, MusicGen) reproducible: `torch.manual_seed` (CPU + MPS) just
around that generation, under the inference locks, then the generator is re-seeded from entropy.

### `POST /stt` (multipart/form-data)
Fields: `file` (audio: wav/mp3/m4a/flac/ogg), `model_id`, optional `language`, optional `timestamps` ("true"/"false"), optional `task` ("transcribe"|"translate"),
optional `params` (a JSON object as text, e.g. `{"timestamps":"word","num_beams":3,"initial_prompt":"VoiceBox, Kokoro"}`, validated like `/tts` params;
invalid JSON → 422 `"Settings must be a JSON object."`). `params.timestamps` (`none|segment|word`) wins over the top-level `timestamps`;
with `word`, each segment is one word.
→ `{"text":"...","language":"en","duration_seconds":12.3,"generation_seconds":1.2,"segments":[{"start":0.0,"end":2.5,"text":"..."}]}`
Audio decoding uses `soundfile`, with macOS `afconvert` or optional `ffmpeg` as fallbacks and SoXR for resampling. Swift converts recordings to 16 kHz mono WAV before upload.

### `POST /models/{model_id:path}/unload` → `{"unloaded":true}`
### `POST /shutdown` → graceful exit.

### Backend implementation notes
- `GET /models/catalog` always includes top-level `"offline": true|false` and `"next_cursor"`.
- Idle footprint: the server never imports torch/transformers until a model loads (engines import lazily).
  A loaded model unused for `config.MODEL_IDLE_UNLOAD_SECONDS` (30 min; env `VOICEBOX_IDLE_UNLOAD_SECONDS`,
  0 disables) is unloaded by an `idle-unloader` thread that sleeps until the next possible expiry and takes the
  same per-model + inference locks as requests, so a model is never unloaded mid-request.
- `POST /shutdown` → `{"shutting_down":true}`, then the process exits.
- `<appsupport>/models.json` stores metadata of downloaded models (`complete` flag); repos with an incomplete entry are not reported as installed.
- Env overrides: `VOICEBOX_APP_SUPPORT` (app support dir), `VOICEBOX_DEVICE` (force cpu/mps).
- Downloads run in a child process (`python -m voicebox_backend.downloads`) with Xet disabled so progress is measurable and cancel is instant.
- `setup_env.sh` also installs spaCy `en_core_web_sm` (needed by Kokoro English G2P) and `pip`.
- `VOICEBOX_PARENT_PID` (set by the app): the server polls it every second and exits if the app died, so a crashed/force-quit app never leaves an orphan backend.
- Catalog detection marks `mlx-community/*`, `onnx-community/*`, `Xenova/*` and `*-mlx`/`*-onnx` repos unsupported even if they carry `transformers` tags; downloads fail fast if a repo has no `.safetensors`/`.bin`/`.pth` weights.
- Generic engines support `musicgen*` for `transformers-tts` and CTC/seq2seq types listed in `registry.PIPELINE_ASR_TYPES` for `transformers-asr`. Parakeet CTC additionally requires an environment with `librosa`. The catalog and installed models reflect that requirement after a reinstall. Other architectures (qwen3_asr, parler_tts, vibevoice, llama-based TTS, ...) and `custom_code` repos are unsupported. The catalog listing expands `config` (same request, no per-row fetch) to get `model_type`.
- All model loads/forward passes run under one process-wide `engines.base.DEVICE_LOCK` (concurrent Metal encoding aborts the process). `/tts` and `/stt` re-check `installed` under the model lock and return 409 if the model was deleted meanwhile.
- Per-model request locks are reference-counted across holders and waiters, then removed. Cache
  misses serialize eviction and loading so even parallel requests keep at most two models in memory.
  Failed loads dispose partial weights before returning an error.
  Model lookup and inference share a request gate so a model cannot be evicted between lookup
  and its forward pass or between chunks of the same request.
- Metadata caches are bounded (32 live catalog queries, 128 model lookups); expired entries are removed
  on access/write. At most four deadline-limited catalog workers can be outstanding. Download
  concurrency is capped at three (429 when full); completed job history is capped at 64 and ten
  minutes. Finished workers release process handles/pipes and keep only a bounded stderr tail.
- Swift session teardown cancels workers and removes observers. Conversion and waveform tasks
  forward cancellation to detached workers; waveform decoding uses 32,768-frame buffers. The app
  keeps at most 16 catalog query results, 512 discovered model records, and 32 per-model voice or
  language entries.
- Bark text is normalised before tokenizing: its BERT vocab has no `…`, `—`, `–` or curly quotes (they became `[UNK]`),
  so they map to `...`, ` - `, `'`, `"`. MMS voices (punctuation stripped by the tokenizer) are generated one sentence
  at a time so sentence ends still pause.
- `/stt` decodes formats libsndfile can't read (m4a/aac/alac/caf) with macOS `/usr/bin/afconvert`, falling back to `ffmpeg` if present. `/tts` returns 400 if the model produced only silence (e.g. emoji, or a script the MMS voice can't pronounce).
- `GET /models/catalog` falls back to offline after ~12s when the Hub doesn't respond. In-process Hub requests
  that set no timeout get socket timeouts (`HF_HUB_ETAG_TIMEOUT` connect, `HF_HUB_DOWNLOAD_TIMEOUT` read; 10s
  each by default), so abandoned catalog workers end and free their slot once the network drops or returns.

## Swift side

- Swift 6 toolchain, language mode 5 (`swiftLanguageModes: [.v5]`) to avoid strict concurrency friction. Platform `.macOS(.v14)`. No third-party Swift packages.
- Build with `swift build` (only Command Line Tools available, NO Xcode, no xcodebuild, no .xcodeproj). Verify every Swift change compiles with `swift build`.
- `APIModels.swift` mirrors the JSON above as `Codable` structs with `JSONDecoder.keyDecodingStrategy = .convertFromSnakeCase`:
  `ModelInfo, VoiceInfo, VoicesResponse, DownloadJob, StorageInfo, HealthInfo, TranscriptionResult, Segment, TTSResult(audioURL, sampleRate, duration, generationSeconds)`.
- `APIClient` (actor or final class, async/await, URLSession): methods
  `health()`, `installedModels()`, `curatedModels()`, `catalog(task:search:limit:supportedOnly:sort:cursor:)`
  (→ `CatalogResult(models, offline, nextCursor, notice?)`),
  `voices(modelID:)`, `startDownload(modelID:)`, `downloads()`, `cancelDownload(jobID:)`, `deleteModel(modelID:)`,
  `storage()`, `synthesize(modelID:text:voice:speed:language:) -> TTSResult` (writes wav into history dir),
  `transcribe(fileURL:modelID:language:timestamps:task:) -> TranscriptionResult` (streams the multipart body from
  a temporary file via `URLSession.upload(for:fromFile:)`), `unload(modelID:)`.
  Model ids containing "/" go in the path verbatim (not percent-encoded slash).
- `AppState` (`@MainActor final class ObservableObject` or `@Observable`): backend status enum
  (`.notInstalled, .installing(log), .starting, .ready, .failed(String)`), installed models, curated models,
  active downloads (polling), selected TTS/STT model ids (persisted in UserDefaults), refresh methods,
  `download(model)`, `delete(model)`. Features observe AppState via `@EnvironmentObject`.
- Layout: one window, no sidebar, editor-style (dense 12pt UI, `Theme.Surface` / `Theme.Dense` tokens, 1px
  hairlines between panes, shared styles in `Design/Styles.swift`). Top: a title bar unified with the window
  (transparent hidden title, full-size content, empty compact toolbar so the traffic lights center in the row):
  "VoiceBox", the task tabs **Text to Speech | Speech to Text** (⌘1/⌘2, persisted as `workspace.task`) and, on
  the right, the Downloads button (progress ring + count while jobs run). A slim notice row appears under it while
  the service is stopped or has failed. Middle: the task panel (Speak / Transcribe), full-bleed on
  `Theme.Surface.canvas`, each with a `ModelChip` (`[⏏] model ⌄`, loading bar while loading or downloading;
  "Select a model to load" when nothing is loaded). Picking a model in the chip's popover loads it (downloading
  first via `AppState.use(_:)`); "Browse other models…" opens `ModelBrowserSheet` (⇧⌘M). Bottom: a 24pt status
  bar (chrome color, no divider): the "Local LLM service · <device|status>" menu (Restart/Stop, Start, Retry,
  Show Log) on the left; the loaded model, the service's memory footprint (read once per model-state change,
  no polling) and keyboard hints on the right.
- Downloads popover (title-bar button): filter field; "Downloading" (progress bar, "x of y · n%", cancel; failed
  jobs show the error with Retry and dismiss); "Downloaded" (all installed models: load-and-use ▶ / unload ⏏,
  Show in Finder, ⋯ with Use for <task>, Unload, Open on Hugging Face, Copy Model ID, Delete… confirmed inline
  with the size freed); empty states; footer with total model disk use and "Open models directory ↗". It uses
  the existing download polling, which runs only while a job is active.
  Settings via the standard `Settings {}` scene (⌘,).
- Model browser: task segments, debounced server-side search (spinner in the field), sort menu, native `List` of
  supported models with Download (progress/cancel) / Use / Show in Finder / ⋯ (Hugging Face page, copy id,
  unload, delete). Infinite scroll: the next page is requested when a row within 8 of the end appears; a spinner
  row shows while loading, a retry row on failure, nothing at the end. Search/sort/task changes cancel stale
  requests and start over.
- Starter models: after setup, once the service is ready and the installed models are known, RootView shows
  `StarterModelsView` unless the user already has a model for both tasks. It recommends Kokoro and Whisper Tiny;
  Download (primary) runs `AppState.use(_:)` for each missing one (download, select, load), Continue leaves while
  downloads run, Skip for Now goes straight to the workspace. `onboarding.starterModelsSeen` makes it one-time.
- History: the Speak panel's right-hand history pane (always shown, 300pt) lists every take, newest first, with an
  animated row on top while one is generating. Each take has play/pause, a scrubbable waveform, its text and
  details, and Download / Delete (hover, context menu; ⇧⌘S downloads the playing or newest take; Space plays it).
  Takes are kept until the user deletes them (per take, or Delete All Takes in the pane's ⋯ menu).
  `HistoryStore.pruneOnLaunch()` keeps every speech take whose audio exists plus the newest transcript, and
  deletes unreferenced audio files in `history/`. `AppSettings.saveToHistory` is always true (kept for
  compatibility). The playback position is published by `AudioPlayer.clock` (`PlaybackClock`), not the player,
  so only views wrapped in `PlaybackPositionReader` redraw while audio plays.
- No idle polling: download polling runs only while a job is active; a login-started service is watched with a
  kqueue process-exit source (no health polling) plus one health check when the app becomes active, which also
  syncs the loaded-model list once. `AppState.idleUnloadedModelIDs` holds models the service released while idle
  (seen gone without an eject); `canReloadAfterIdle(_:)` lets Generate/Transcribe proceed and reload them with the
  chip's loading bar, and the shown task's model reloads automatically on activation or task switch.
- Release builds use `-Osize` and `-dead_strip`; `build_app.sh` strips local/debug symbols before signing.
- Design: clean, minimal, native. System fonts, SF Symbols, `.regularMaterial` backgrounds, accent color, generous spacing, subtle animations, empty states that tell the user what to do, keyboard shortcuts (⌘↩ generate, Space play/pause, ⌘R record).

### Swift implementation notes (as built)
- `BackendStatus` additionally has `.stopped` (installed but not running). It lives in `BackendManager.swift`; `AppState.backendStatus` mirrors `BackendManager.status`.
- Toolchain: macOS 27 SDK declares SwiftUI `@State`/`@Entry` as macros whose plugin ships only with Xcode. `Package.swift` adds `-plugin-path` to Xcode's `libSwiftUIMacros.dylib` when present; otherwise build with `SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk swift build`.
- `Resources/Info.plist` is embedded into the dev binary via `-sectcreate __TEXT __info_plist`.
- The app turns SIGTERM/SIGINT into `NSApp.terminate` so the backend is stopped via `willTerminate`; `TranscribeSession.activate()` is called at launch.
- Packaging extras: `scripts/toolchain.sh`, `scripts/make_icon.swift`, `Resources/VoiceBox.entitlements`, `Makefile`.
- Menu commands broadcast `Notification.Name.voiceBoxPrimaryAction` (⌘↩), `.voiceBoxToggleRecording` (⌘R), `.voiceBoxOpenAudioFile` (⌘O); feature views subscribe with `.onReceive`. Space is not a menu shortcut (it would break typing) — views handle it with `.onKeyPress(.space)`.
