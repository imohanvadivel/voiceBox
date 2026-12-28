import AppKit
import Foundation
import SwiftUI

extension Notification.Name {
    static let voiceBoxPrimaryAction = Notification.Name("VoiceBox.primaryAction")
    static let voiceBoxToggleRecording = Notification.Name("VoiceBox.toggleRecording")
    static let voiceBoxOpenAudioFile = Notification.Name("VoiceBox.openAudioFile")
}

/// Logic checks for the single-page workspace: task picker persistence, model-load gating,
/// generation progress estimate, speed labels, plain-language errors and model capabilities. No service needed.
extension JSONDecoder {
    static var voiceBoxForChecks: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }
}

@main
struct WorkspaceChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(description: message) }
    }

    @MainActor
    static func run() throws {
        AppSettings.registerDefaults()
        let defaults = UserDefaults.standard

        // Task picker: defaults to TTS, persists the choice.
        defaults.removeObject(forKey: WorkspaceTask.storageKey)
        let app = AppState(backend: BackendManager())
        try expect(app.selectedTask == .tts, "Workspace should default to Text to Speech")
        app.selectedTask = .stt
        try expect(defaults.string(forKey: WorkspaceTask.storageKey) == "stt", "Task choice was not persisted")
        try expect(AppState(backend: BackendManager()).selectedTask == .stt, "Persisted task was not restored")
        try expect(WorkspaceTask.tts.modelTask == .tts && WorkspaceTask.stt.modelTask == .stt, "Task → model task mapping")
        defaults.removeObject(forKey: WorkspaceTask.storageKey)
        print("PASS: task picker persistence")

        let link = "https://huggingface.co/facebook/mms-tts-tam/tree/main?source=test#files"
        try expect(ModelCatalogBrowser.searchTerm(link) == "facebook/mms-tts-tam", "Model link to repo ID")
        try expect(ModelCatalogBrowser.searchTerm("openai/whisper-tiny") == "openai/whisper-tiny", "Bare ID")
        try expect(ModelCatalogBrowser.searchTerm("speech models") == "speech models", "Plain search")
        try expect(ModelCatalogBrowser.searchTerm("hf.co/openai/whisper-tiny?ref=demo") == "openai/whisper-tiny", "Short link")
        for invalid in ["https://example.com/private/file", "file:///Users/test/voice.wav",
                        "/Users/test/example", "https://huggingface.co/datasets/owner/name",
                        "example.com/private", "docs/sub/file", "../private", "owner/name?auth=secret"] {
            try expect(ModelCatalogBrowser.searchTerm(invalid) == nil, "Never forward unrelated links or paths")
        }
        print("PASS: model links and search terms")

        // Nothing is loaded before the service reports it, so Generate stays disabled.
        try expect(app.loadedModelIDs.isEmpty, "No model should be loaded at launch")
        try expect(app.loadedModel(for: .tts) == nil, "loadedModel(for:) must be nil when nothing is loaded")
        let session = SpeakSession()
        session.text = "Hello there."
        try expect(!session.canGenerate(app: app), "Generate must be disabled until a model is loaded")
        // Loading without a running service reports an error instead of hanging in a loading state.
        app.load(modelID: "hexgrad/Kokoro-82M")
        try expect(!app.isLoadingModel("hexgrad/Kokoro-82M"), "Load must not start while the service is down")
        try expect(app.lastError != nil, "Load without a service should explain why")
        app.lastError = nil
        print("PASS: generate gated on a loaded model")

        // Progress estimate: monotonic, starts above zero, never reaches 100% on its own.
        var last = 0.0
        for step in 0...400 {
            let p = SpeakSession.estimatedProgress(elapsed: Double(step) * 0.1, expected: 5)
            try expect(p >= last - 1e-9, "Progress went backwards at step \(step)")
            try expect(p > 0 && p < 0.97 + 1e-9, "Progress out of range: \(p)")
            last = p
        }
        try expect(abs(SpeakSession.estimatedProgress(elapsed: 5, expected: 5) - 0.85) < 1e-9, "85% at the estimate")
        try expect(SpeakSession.estimatedProgress(elapsed: -1, expected: 0) > 0, "Handles bad input")
        print("PASS: generation progress estimate")

        // Speed labels.
        try expect(SpeakView.speedLabel(1) == "1×", "1× label")
        try expect(SpeakView.speedLabel(1.25) == "1.25×", "1.25× label")
        try expect(SpeakView.speedLabel(0.5) == "0.5×", "0.5× label")
        try expect(SpeakView.speedLabel(1.0500001) == "1.05×", "rounding")
        try expect(SpeakView.speedOptions(including: 1) == SpeakSession.speedSteps, "Speed steps")
        try expect(SpeakView.speedOptions(including: 1.3).contains(1.3), "Custom speed stays selectable")
        print("PASS: speed labels")

        // Errors read in plain language.
        for error: Error in [APIError.backendUnavailable, APIError.server(status: 500, message: "Speech generation failed: boom"),
                             APIError.server(status: 409, message: "x"), APIError.transport("The request timed out.")] {
            let message = SpeakSession.errorState(for: error, modelName: "Kokoro").message
            try expect(!["backend", "python", "engine", "service"].contains { message.lowercased().contains($0) },
                       "Jargon in error: \(message)")
        }
        try expect(SpeakSession.errorState(for: APIError.server(status: 500, message: "Speech generation failed: boom"),
                                           modelName: "Kokoro").message == "Couldn't generate speech. Boom.", "500 message")
        print("PASS: plain-language errors")

        try capabilityChecks()
        try transcribeChecks(app: app)
    }

    static let capabilitiesFixture = #"""
    {
      "model_id": "facebook/mms-tts-eng",
      "engine": "vits",
      "task": "tts",
      "parameters": [
        {"id": "speed", "label": "Speed", "type": "float", "min": 0.5, "max": 2.0, "step": 0.05, "default": 1,
         "group": "basic", "help": "Speaking rate.", "unit": "×"},
        {"id": "noise_scale", "label": "Expressiveness", "type": "float", "min": 0.0, "max": 1.5, "step": 0.05,
         "default": 0.667, "group": "advanced", "help": "Higher values add variation in intonation."},
        {"id": "seed", "label": "Seed", "type": "int", "min": 0, "max": 2147483647, "default": null, "nullable": true,
         "group": "advanced", "help": "Leave empty for random."},
        {"id": "timestamps", "label": "Timestamps", "type": "enum", "default": "none",
         "options": [{"value": "none", "label": "Off"}, {"value": "segment", "label": "Segments"},
                     {"value": "word", "label": "Words"}], "group": "basic"},
        {"id": "sample", "label": "Sample", "type": "bool", "default": true, "group": "advanced", "requires_reload": true},
        {"id": "prompt", "label": "Vocabulary hint", "type": "string", "default": null, "nullable": true, "group": "advanced"},
        {"id": "beams", "label": "Beams", "type": "int", "min": 1, "max": 8, "default": 1, "group": "fancy"},
        {"id": "future", "label": "Future", "type": "tensor", "group": "advanced"}
      ],
      "markup": {"summary": "Plain text.", "rules": [
        {"title": "Custom pronunciation", "syntax": "[word](/phonemes/)", "example": "[Kokoro](/kˈOkəɹO/)",
         "description": "Replace a word's pronunciation."}]},
      "samples": [{"id": "pauses", "title": "Pauses", "symbol": "ellipsis", "text": "First, take a breath. Then let it go."},
                  {"id": "blank", "title": "Blank", "text": "  "},
                  {"id": "story", "title": "Narration", "text": "Once upon a time."}],
      "guide": "Spell out numbers.\n\n- Use `plain text`\n- Keep sentences short",
      "model_card_url": "https://huggingface.co/facebook/mms-tts-eng"
    }
    """#

    /// Capabilities decoding, choosing request params, per-model persistence and sample insertion.
    @MainActor
    static func capabilityChecks() throws {
        let caps = try JSONDecoder.voiceBoxForChecks.decode(ModelCapabilities.self, from: Data(capabilitiesFixture.utf8))
        try expect(caps.modelId == "facebook/mms-tts-eng" && caps.engine == "vits", "Capabilities header")
        try expect(caps.parameters.map(\.id) == ["speed", "noise_scale", "seed", "timestamps", "sample", "prompt", "beams"],
                   "Unknown parameter types are dropped: \(caps.parameters.map(\.id))")
        let speed = try unwrap(caps.parameter("speed"))
        try expect(speed.type == .float && speed.defaultValue == .double(1) && speed.group == .basic && speed.unit == "×",
                   "A float default written as 1 decodes as a double")
        let seed = try unwrap(caps.parameter("seed"))
        try expect(seed.type == .int && seed.nullable && seed.defaultValue == nil && seed.max == 2147483647, "Nullable int")
        let timestamps = try unwrap(caps.parameter("timestamps"))
        try expect(timestamps.type == .enum && timestamps.options.map(\.label) == ["Off", "Segments", "Words"]
                   && timestamps.defaultValue == .string("none"), "Enum options")
        let sample = try unwrap(caps.parameter("sample"))
        try expect(sample.type == .bool && sample.defaultValue == .bool(true) && sample.requiresReload, "Bool + requires_reload")
        let prompt = try unwrap(caps.parameter("prompt"))
        try expect(prompt.type == .string && prompt.nullable && prompt.defaultValue == nil, "Nullable string")
        try expect(caps.parameter("beams")?.group == .advanced, "Unknown groups go to the Options popover")
        try expect(caps.basicParameters.map(\.id) == ["speed", "timestamps"], "Basic group")
        try expect(caps.samples.map(\.id) == ["pauses", "story"], "Blank samples are dropped")
        let minimal = try JSONDecoder.voiceBoxForChecks.decode(ModelCapabilities.self,
                                                               from: Data(#"{"model_id":"x/y","parameters":[]}"#.utf8))
        try expect(minimal.samples.isEmpty && minimal.parameters.isEmpty, "Minimal capabilities")
        print("PASS: capabilities decoding (float, int, bool, enum, string, nullable, lenient)")

        // Request params: only valid non-default values, clamped, never top-level fields or unknown keys.
        let stored: [String: ParamValue] = [
            "speed": .double(1.5), "noise_scale": .double(9), "seed": .double(41.6), "timestamps": .string("word"),
            "sample": .bool(true), "prompt": .string("  "), "beams": .int(1), "gone": .int(3),
        ]
        let params = ParamResolver.requestParams(schema: caps.parameters, stored: stored, excluding: SpeakSession.topLevelParamIDs)
        try expect(params == ["noise_scale": .double(1.5), "seed": .int(42), "timestamps": .string("word")],
                   "Request params: \(params)")
        try expect(ParamResolver.requestParams(schema: caps.parameters, stored: ["timestamps": .string("bogus"),
                                                                               "noise_scale": .double(0.667)]).isEmpty,
                   "Unknown enum values and defaults are not sent")
        let noiseScale = try unwrap(caps.parameter("noise_scale"))
        try expect(ParamResolver.coerce(.double(-3), for: seed) == .int(0), "Ints clamp to their range")
        try expect(ParamResolver.coerce(.string("0.8"), for: noiseScale) == .double(0.8),
                   "Numeric text coerces to a number")
        try expect(ParamResolver.usesTextField(seed) && !ParamResolver.usesTextField(speed), "Seeds get a text field")
        let presets = ParamResolver.presets(for: speed, including: 1.37)
        try expect(presets.contains(1) && presets.contains(1.37) && presets.first == 0.5 && presets.last == 2,
                   "Presets span the range and include default and current: \(presets)")
        try expect(ParamResolver.display(.double(0.667), for: noiseScale) == "0.67",
                   "Values display at the step's precision")
        try expect(ParamResolver.display(nil, for: seed) == "Automatic", "An empty nullable value reads as automatic")
        let body = try JSONEncoder().encode(params)
        let decoded = try JSONDecoder().decode([String: ParamValue].self, from: body)
        try expect(decoded == params, "Params round-trip through JSON unchanged")
        let json = String(decoding: body, as: UTF8.self)
        try expect(json.contains("\"seed\":42") && json.contains("\"noise_scale\":1.5"), "Params encode as JSON scalars: \(json)")
        print("PASS: request params (non-defaults only, clamped to range)")

        // Persistence per model: only non-default values, isolated per model, survive a new store.
        let suite = "voicebox-param-check-\(UUID().uuidString)"
        let defaults = try unwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ModelParamStore(defaults: defaults)
        let noise = try unwrap(caps.parameter("noise_scale"))
        store.set(.double(0.9), for: noise, modelID: "a/one")
        store.set(.int(7), for: seed, modelID: "a/one")
        store.set(.double(0.3), for: noise, modelID: "b/two")
        let reread = ModelParamStore(defaults: defaults)
        try expect(reread.values(for: "a/one") == ["noise_scale": .double(0.9), "seed": .int(7)], "Values persist per model")
        try expect(reread.values(for: "b/two") == ["noise_scale": .double(0.3)], "Models don't share values")
        try expect(reread.hasNonDefault(caps.advancedParameters, modelID: "a/one"), "Changed values flag the ⚙ dot")
        reread.set(.double(0.667), for: noise, modelID: "a/one")
        reread.set(nil, for: seed, modelID: "a/one")
        try expect(reread.values(for: "a/one").isEmpty && defaults.object(forKey: ModelParamStore.keyPrefix + "a/one") == nil,
                   "Default values are forgotten, not stored")
        try expect(!reread.hasNonDefault(caps.advancedParameters, modelID: "a/one"), "No dot at defaults")
        reread.set(.double(5), for: noise, modelID: "b/two")
        try expect(reread.storedValue(noise, modelID: "b/two") == .double(1.5), "Stored values are clamped")
        reread.reset(caps.advancedParameters, modelID: "b/two")
        try expect(ModelParamStore(defaults: defaults).values(for: "b/two").isEmpty, "Reset to Defaults clears the model")
        reread.set(.bool(false), for: sample, modelID: "c/three", modelLoaded: false)
        try expect(!reread.pendingReload.contains("c/three"), "No reload needed for a model that isn't loaded")
        reread.set(.bool(true), for: sample, modelID: "c/three", modelLoaded: true)
        try expect(reread.pendingReload.contains("c/three"), "A load-time setting changed on a loaded model asks for a reload")
        reread.set(.bool(true), for: noise, modelID: "c/three") // wrong type: ignored
        try expect(reread.values(for: "c/three").isEmpty, "Invalid values are not stored")
        print("PASS: params persist per model (non-defaults only)")

        // Requests carry params only with capabilities; speed is clamped and stays top-level.
        let paramSession = SpeakSession()
        paramSession.text = "Hello."
        let mms = ModelInfo(id: "a/one", name: "MMS", task: .tts, engine: "vits", supported: true, installed: true)
        let speedKeys = ["a/one", "k/kokoro", "m/music"].map { SettingsKey.speedPrefix + $0 }
        let savedDefaultSpeed = UserDefaults.standard.object(forKey: SettingsKey.defaultSpeed)
        defer {
            speedKeys.forEach(UserDefaults.standard.removeObject(forKey:))
            UserDefaults.standard.set(savedDefaultSpeed, forKey: SettingsKey.defaultSpeed)
        }
        paramSession.setSpeed(3, for: "a/one")
        reread.set(.double(1.2), for: noise, modelID: "a/one")
        let withCaps = paramSession.makeRequest(model: mms, capabilities: caps, params: reread)
        try expect(withCaps.speed == 2 && withCaps.params == ["noise_scale": .double(1.2)],
                   "Speed clamps to the model's range and settings attach: \(withCaps.params)")
        let without = paramSession.makeRequest(model: mms, capabilities: nil, params: reread)
        try expect(without.params.isEmpty && without.speed == 2, "No params without capabilities, built-in speed range")
        print("PASS: synthesis requests attach settings")

        // Speed is per model: the Default speed setting applies until a model gets its own, and a
        // model whose settings have no speed (MusicGen) always gets 1×.
        AppSettings.defaultSpeed = 1.5
        let music = try JSONDecoder.voiceBoxForChecks.decode(ModelCapabilities.self, from: Data(#"""
            {"model_id": "m/music", "engine": "transformers-tts", "parameters": [
              {"id": "guidance_scale", "label": "Guidance", "type": "float", "min": 1, "max": 10, "default": 3,
               "group": "advanced"}]}
            """#.utf8))
        let musicModel = ModelInfo(id: "m/music", name: "MusicGen", task: .tts, engine: "transformers-tts",
                                   supported: true, installed: true)
        let kokoroModel = ModelInfo(id: "k/kokoro", name: "Kokoro", task: .tts, engine: "kokoro", supported: true,
                                    installed: true)
        let speeds = SpeakSession()
        speeds.text = "Hello."
        try expect(speeds.makeRequest(model: kokoroModel, capabilities: caps).speed == 1.5,
                   "The Default speed setting carries over to models without their own speed")
        speeds.setSpeed(2, for: "k/kokoro")
        speeds.setSpeed(2, for: "m/music")
        try expect(speeds.makeRequest(model: musicModel, capabilities: music).speed == 1,
                   "A model without a speed setting is never time-stretched")
        try expect(speeds.makeRequest(model: kokoroModel, capabilities: caps).speed == 2, "Each model keeps its speed")
        speeds.setSpeed(0.75, for: "a/one")
        try expect(SpeakSession().speed(for: "k/kokoro", capabilities: caps) == 2
                   && SpeakSession().speed(for: "a/one", capabilities: caps) == 0.75, "Per-model speed persists")
        print("PASS: speed is per model, 1× for models without speed")

        // Samples: the untouched starter follows the model's first sample; picking one replaces the
        // text and sticks; the neutral starter returns only while nothing was typed.
        let speech = SpeakSession()
        try expect(speech.text == SpeakSamples.starter && speech.isStarterText, "Starts with the neutral passage")
        try expect(!SpeakSamples.starter.contains("[") && SpeakSamples.starter.rangeOfCharacter(from: .decimalDigits) == nil,
                   "The neutral passage has no markup or digits")
        speech.updateStarterPassage(with: caps)
        try expect(speech.text == caps.samples[0].text && speech.isStarterText, "Untouched text follows the model's first sample")
        speech.updateStarterPassage(with: minimal)
        try expect(speech.text == SpeakSamples.starter, "Models without samples get the neutral passage")
        speech.applySample(caps.samples[1])
        try expect(speech.text == "Once upon a time." && !speech.isStarterText, "Picking a sample replaces the text")
        speech.updateStarterPassage(with: caps)
        try expect(speech.text == "Once upon a time.", "A picked sample isn't replaced by model changes")
        speech.text = "My own words."
        speech.updateStarterPassage(with: nil)
        try expect(speech.text == "My own words.", "Typed text is never replaced")
        print("PASS: sample insertion and starter passage")

        // The in-memory cache: exact entry for samples, same-model fallback for settings.
        let cache = ModelCapabilitiesStore()
        let keyA = ModelCapabilitiesStore.key(modelID: "k/x", voice: "af_heart", language: nil)
        let keyB = ModelCapabilitiesStore.key(modelID: "k/x", voice: "jf_alpha", language: nil)
        try expect(keyA != keyB, "Voices get their own entries")
        cache.store(caps, for: keyA, modelID: "k/x")
        try expect(cache.capabilities(for: keyA) == caps && cache.capabilities(for: keyB) == nil, "Exact lookup")
        try expect(cache.parameterSource(for: keyB, modelID: "k/x") == caps, "Settings stay while another voice loads")
        try expect(cache.parameterSource(for: keyB, modelID: "other/model") == nil, "No fallback across models")
        print("PASS: capabilities cache")

        try expect(TranscribeCapabilities.timestampsEnabled(.string("segment"))
                   && TranscribeCapabilities.timestampsEnabled(.bool(true))
                   && !TranscribeCapabilities.timestampsEnabled(.string("none"))
                   && !TranscribeCapabilities.timestampsEnabled(nil), "Timestamps setting values")
        print("PASS: transcription timestamps setting")
    }

    /// Capabilities fetches are shared per key and survive a requester going away.
    @MainActor
    static func capabilityFetchChecks() async throws {
        let caps = try JSONDecoder.voiceBoxForChecks.decode(ModelCapabilities.self, from: Data(capabilitiesFixture.utf8))
        let store = ModelCapabilitiesStore()
        let key = ModelCapabilitiesStore.key(modelID: "r/a", voice: nil, language: nil)
        var calls = 0
        var pending: CheckedContinuation<ModelCapabilities, Error>?
        let slowFetch: @MainActor () async throws -> ModelCapabilities = {
            calls += 1
            return try await withCheckedThrowingContinuation { pending = $0 }
        }
        // Model A → B → A while A's first fetch is still running: the old requester is cancelled.
        let first = Task { await store.load(modelID: "r/a", voice: nil, language: nil, fetch: slowFetch) }
        while pending == nil { await Task.yield() }
        first.cancel()
        let again = Task { await store.load(modelID: "r/a", voice: nil, language: nil, fetch: slowFetch) }
        for _ in 0..<10 { await Task.yield() }
        try expect(store.state(for: key) == .loading, "A cancelled requester cleared the shared fetch")
        pending?.resume(returning: caps)
        await again.value
        await first.value
        try expect(calls == 1 && store.capabilities(for: key) == caps,
                   "The current requester gets the result of the shared fetch (calls: \(calls))")
        // A failure is recorded and retried by the next request.
        struct Offline: Error {}
        let failKey = ModelCapabilitiesStore.key(modelID: "r/b", voice: nil, language: nil)
        await store.load(modelID: "r/b", voice: nil, language: nil) { throw Offline() }
        try expect(store.state(for: failKey) == .failed, "A failed fetch is recorded")
        await store.load(modelID: "r/b", voice: nil, language: nil) { caps }
        try expect(store.capabilities(for: failKey) == caps, "A failed fetch is retried")
        print("PASS: capabilities fetches are shared and survive model switches")
    }

    static func unwrap<T>(_ value: T?, _ message: String = "Unexpected nil") throws -> T {
        guard let value else { throw Failure(description: message) }
        return value
    }

    /// Speech to text: model capabilities, effective options, gating, export formats, error copy.
    @MainActor
    static func transcribeChecks(app: AppState) throws {
        func stt(_ id: String, engine: String?, languages: [String]?) -> ModelInfo {
            ModelInfo(id: id, name: id, task: .stt, engine: engine, supported: true, installed: true, languages: languages)
        }
        let multi = TranscribeCapabilities.of(stt("openai/whisper-small", engine: "whisper", languages: ["multilingual"]))
        try expect(multi.canTranslate && multi.canChooseLanguage, "Multilingual Whisper should translate and pick languages")
        try expect(multi.languages.count == 99 && Set(multi.languages).count == 99, "Whisper language list should be complete")
        for english in [stt("openai/whisper-small.en", engine: "whisper", languages: nil),
                        stt("distil-whisper/distil-large-v3", engine: "whisper", languages: ["en"])] {
            let caps = TranscribeCapabilities.of(english)
            try expect(!caps.canTranslate && !caps.canChooseLanguage && caps.fixedLanguage == "en",
                       "\(english.id) is English-only")
            let opts = caps.options(language: "de", timestamps: true, translate: true)
            try expect(opts == TranscribeOptions(language: "", timestamps: true, translate: false),
                       "English-only models must not send a language or translate")
        }
        let ctc = TranscribeCapabilities.of(stt("facebook/wav2vec2-base-960h", engine: "transformers-asr", languages: ["en"]))
        try expect(!ctc.canTranslate && !ctc.canChooseLanguage, "Non-Whisper models take no language/translate option")
        let none = TranscribeCapabilities.of(nil)
        try expect(none.canTranslate && none.canChooseLanguage, "With nothing loaded every option is offered")
        try expect(multi.options(language: "de", timestamps: false, translate: true)
                   == TranscribeOptions(language: "de", timestamps: false, translate: true), "Valid options pass through")
        try expect(multi.options(language: "xx", timestamps: false, translate: false).language.isEmpty,
                   "Unknown language falls back to auto-detect")
        try expect(TranscribeLanguage.name(for: "de") == "German" && TranscribeLanguage.name(for: "jw") == "Javanese",
                   "Language names")
        try expect(TranscribeLanguage.name(for: "") == nil && TranscribeLanguage.name(for: nil) == nil, "Auto has no name")
        try expect(TranscribeLanguage.whisperCodes.allSatisfy { code in
                       TranscribeLanguage.name(for: code).map { $0 != code.uppercased() && $0.count >= 3 } ?? false },
                   "Every Whisper language needs a readable name")
        print("PASS: transcribe model capabilities and options")

        // A run's options belong to their model: Whisper settings never reach a CTC model.
        let whisperCaps = try JSONDecoder.voiceBoxForChecks.decode(ModelCapabilities.self, from: Data(#"""
            {"model_id": "openai/whisper-small", "engine": "whisper", "parameters": [
              {"id": "timestamps", "label": "Timestamps", "type": "enum", "default": "none", "group": "basic",
               "options": [{"value": "none", "label": "Off"}, {"value": "segment", "label": "Segments"}]},
              {"id": "num_beams", "label": "Beams", "type": "int", "min": 1, "max": 8, "default": 1, "group": "advanced"}]}
            """#.utf8))
        let ctcCaps = try JSONDecoder.voiceBoxForChecks.decode(ModelCapabilities.self,
                                                               from: Data(#"{"model_id":"facebook/wav2vec2-base-960h","parameters":[]}"#.utf8))
        let suite = "voicebox-run-check-\(UUID().uuidString)"
        let runDefaults = try unwrap(UserDefaults(suiteName: suite))
        defer { runDefaults.removePersistentDomain(forName: suite) }
        let runParams = ModelParamStore(defaults: runDefaults)
        runParams.set(.int(4), for: try unwrap(whisperCaps.parameter("num_beams")), modelID: "openai/whisper-small")
        runParams.set(.string("segment"), for: try unwrap(whisperCaps.parameter("timestamps")), modelID: "openai/whisper-small")
        let models = ["openai/whisper-small": (stt("openai/whisper-small", engine: "whisper", languages: ["multilingual"]), whisperCaps),
                      "facebook/wav2vec2-base-960h": (stt("facebook/wav2vec2-base-960h", engine: "transformers-asr",
                                                          languages: ["en"]), ctcCaps)]
        var resolved: [String] = []
        let run = TranscribeRun(modelID: "openai/whisper-small") { id in
            resolved.append(id)
            return TranscribeOptions.resolve(model: models[id]?.0, capabilities: models[id]?.1, language: "de",
                                             translate: true, legacyTimestamps: true, paramStore: runParams)
        }
        try expect(run.options == TranscribeOptions(language: "de", timestamps: true, translate: true,
                                                    params: ["num_beams": .int(4), "timestamps": .string("segment")]),
                   "Whisper run options: \(run.options)")
        try expect(run.options(for: "openai/whisper-small") == run.options && resolved == ["openai/whisper-small"],
                   "Options captured for the model are reused for it")
        let switched = run.options(for: "facebook/wav2vec2-base-960h")
        try expect(switched == TranscribeOptions(language: "", timestamps: false, translate: false),
                   "Switching to a CTC model re-resolves its options: \(switched)")
        let undescribed = TranscribeOptions.resolve(model: models["facebook/wav2vec2-base-960h"]?.0, capabilities: nil,
                                                    language: "de", translate: true, legacyTimestamps: true,
                                                    paramStore: runParams)
        try expect(undescribed == TranscribeOptions(language: "", timestamps: true, translate: false),
                   "Without capabilities: no settings, built-in timestamps checkbox")
        print("PASS: transcribe options follow the model that runs")

        // One thing at a time, and Transcribe stays disabled until a model is loaded and audio is chosen.
        let session = TranscribeSession()
        try expect(session.blockReason(app: app, isRecording: true) == "Stop recording first", "Recording blocks transcribe")
        try expect(!session.canTranscribe(app: app, isRecording: false), "Transcribe must be disabled without a service")
        try expect(session.blockReason(app: app, isRecording: false) == "Waiting for the local LLM service",
                   "Explains the missing service")
        print("PASS: transcribe gating")

        // Export formats.
        let result = TranscriptionResult(text: "Hello there. General Kenobi.", language: "en", durationSeconds: 4,
                                         generationSeconds: 1,
                                         segments: [Segment(start: 0, end: 1.5, text: " Hello there."),
                                                    Segment(start: 62.345, end: 63, text: "General Kenobi.")])
        let vtt = TranscriptExport.vtt(result)
        try expect(vtt.hasPrefix("WEBVTT\n\n"), "VTT header")
        try expect(vtt.contains("00:01:02.345 --> 00:01:03.000\nGeneral Kenobi."), "VTT cue: \(vtt)")
        try expect(TranscriptExport.srt(result).contains("2\n00:01:02,345 --> 00:01:03,000\n"), "SRT cue")
        try expect(TranscriptExport.plainText(result, timestamps: true).contains("[1:02] General Kenobi."), "Timestamped text")
        let plain = TranscriptionResult(text: "Just text", language: nil, durationSeconds: 3, generationSeconds: nil, segments: nil)
        try expect(TranscriptExport.vtt(plain).contains("00:00:00.000 --> 00:00:03.000\nJust text"), "VTT fallback cue")
        try expect(TranscriptExport.Format.allCases.filter { !$0.needsTimestamps } == [.text], "Only .txt without timestamps")
        let words = TranscriptionResult(text: "a b c d", language: "en", durationSeconds: 2, generationSeconds: nil,
                                        segments: [Segment(start: 0, end: 0.2, text: "a"), Segment(start: 0.2, end: 0.4, text: "b"),
                                                   Segment(start: 0.4, end: 0.4, text: "c"), Segment(start: 0.6, end: 0.3, text: "d"),
                                                   Segment(start: 1.5, end: 1.5, text: "e")])
        let wordSRT = TranscriptExport.srt(words)
        for cue in ["00:00:00,000 --> 00:00:00,200\na", "00:00:00,200 --> 00:00:00,400\nb",
                    "00:00:00,400 --> 00:00:00,600\nc", "00:00:00,600 --> 00:00:01,100\nd", "00:00:01,500 --> 00:00:02,000\ne"] {
            try expect(wordSRT.contains(cue), "Word cues keep their timing, repairs stop at the next cue: \(cue)\n\(wordSRT)")
        }
        try expect(TranscriptExport.vtt(words).contains("00:00:00.000 --> 00:00:00.200\na"), "VTT keeps short cues")
        print("PASS: transcript export formats")

        // Plain-language errors.
        let messages = [APIError.backendUnavailable, .server(status: 500, message: "Transcription failed: RuntimeError MPS"),
                        .server(status: 409, message: "x"), .decoding("keyNotFound")].map(TranscribeSession.friendlyMessage)
        for message in messages {
            try expect(!["Python", "engine", "backend", "RuntimeError", "MPS", "keyNotFound"].contains { message.contains($0) },
                       "Technical detail leaked into an error: \(message)")
        }
        try expect(TranscribeSession.friendlyMessage(for: APIError.server(status: 400, message: "The uploaded audio file is empty."))
                   == "The uploaded audio file is empty.", "Validation messages pass through")
        print("PASS: transcribe error messages")

        // Shell: model selector and idle-unload state without a service.
        try expect(!app.canReloadAfterIdle("hexgrad/Kokoro-82M"), "Nothing reloads while the service is down")
        try expect(app.idleUnloadedModelIDs.isEmpty && app.pendingLoadModelIDs.isEmpty, "Clean model state at launch")
        try expect(app.pendingDownload(for: .tts) == nil, "No pending download at launch")
        let kokoro = ModelInfo(id: "hexgrad/Kokoro-82M", name: "Kokoro", task: .tts, engine: "kokoro", supported: true,
                               unsupportedReason: nil, installed: false, sizeBytes: 355_500_000, description: nil,
                               languages: ["en"], downloads: nil, likes: nil, curated: true, recommended: true, hasVoices: true)
        app.use(kokoro)  // service down: explains instead of queueing a download
        try expect(app.lastError == AppState.serviceNotRunningMessage, "use(_:) without a service should explain why")
        try expect(app.pendingLoadModelIDs.isEmpty, "use(_:) must not queue a load while the service is down")
        try expect(!AppState.serviceNotRunningMessage.localizedCaseInsensitiveContains("backend")
                   && !AppState.serviceNotRunningMessage.localizedCaseInsensitiveContains("python"),
                   "Service message should be plain language")
        app.lastError = nil
        print("PASS: model selector state")

        // Shell: Downloads popover summary, title-bar progress, service memory and theme tokens.
        func dl(_ id: String, _ status: DownloadStatus, done: Int64? = nil, total: Int64? = nil, progress: Double? = nil) -> DownloadJob {
            DownloadJob(id: id, modelId: "m/\(id)", status: status, downloadedBytes: done, totalBytes: total, progress: progress)
        }
        try expect(DownloadsSummary.fraction(of: [dl("q", .queued)]) == nil, "All-queued downloads show a waiting ring")
        let weighted = DownloadsSummary.fraction(of: [dl("a", .downloading, done: 100, total: 100, progress: 1),
                                                      dl("b", .downloading, done: 0, total: 300, progress: 0)])
        try expect(weighted.map { abs($0 - 0.25) < 1e-9 } == true, "Ring progress is weighted by size: \(String(describing: weighted))")
        let unweighted = DownloadsSummary.fraction(of: [dl("a", .downloading, progress: 0.5), dl("b", .queued)])
        try expect(unweighted.map { abs($0 - 0.25) < 1e-9 } == true, "Ring progress averages jobs without sizes")
        try expect(DownloadsSummary.progressText(dl("q", .queued)) == "Waiting…", "Queued text")
        let text = DownloadsSummary.progressText(dl("a", .downloading, done: 123_000_000, total: 330_000_000, progress: 0.42))
        try expect(text.hasSuffix(" · 42%") && text.contains(" of "), "Progress text: \(text)")
        try expect(DownloadsSummary.progressText(dl("a", .downloading, progress: 0.5)) == "50%", "Progress without sizes")
        try expect((ServiceMemory.footprint(pid: getpid()) ?? 0) > 0, "Process footprint is readable")
        try expect(ServiceMemory.footprint(pid: 0x7FFF_FFF0) == nil, "Missing process has no footprint")
        func hex(_ color: Color, dark: Bool) -> String {
            var out = ""
            NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                let c = NSColor(color).usingColorSpace(.sRGB)!
                out = String(format: "%02X%02X%02X", Int(c.redComponent * 255 + 0.5),
                             Int(c.greenComponent * 255 + 0.5), Int(c.blueComponent * 255 + 0.5))
            }
            return out
        }
        try expect(hex(Theme.Surface.canvas, dark: true) == "10141D" && hex(Theme.Surface.canvas, dark: false) == "FFFFFF",
                   "Canvas adapts to light and dark")
        for token in [Theme.Surface.chrome, Theme.Surface.raised, Theme.Surface.hairline, Theme.Surface.textPrimary] {
            try expect(hex(token, dark: true) != hex(token, dark: false), "Surface tokens adapt to the appearance")
        }
        try expect(hex(Theme.Surface.hairline, dark: true) != hex(Theme.Surface.raised, dark: true)
                   && hex(Theme.Surface.hairline, dark: true) != hex(Theme.Surface.chrome, dark: true),
                   "Hairlines must be visible on raised and chrome surfaces")
        print("PASS: downloads summary, service memory and theme tokens")

        // Catalog pages decode their cursor.
        let page = try JSONDecoder.voiceBoxForChecks.decode(ModelsResponse.self, from: Data("""
        {"models":[{"id":"a/b","name":"B","task":"tts","engine":"vits","supported":true,"installed":false},
                   {"id":"x/y","name":"Y","task":null,"supported":false,"installed":false}],
         "next_cursor":"q1:40","offline":false}
        """.utf8))
        try expect(page.models.map(\.id) == ["a/b"] && page.nextCursor == "q1:40", "Catalog page/cursor decoding")
        let last = try JSONDecoder.voiceBoxForChecks.decode(ModelsResponse.self,
                                                            from: Data(#"{"models":[],"next_cursor":null,"offline":true}"#.utf8))
        try expect(last.nextCursor == nil && last.offline == true, "End of catalog decodes as nil cursor")
        print("PASS: catalog cursor decoding")

        // History keeps every playable take on launch, plus only the newest transcript.
        let historyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicebox-history-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: historyDir) }
        let index = historyDir.appendingPathComponent("history.json")
        let seed = HistoryStore(indexURL: index, pruneOnLoad: false)
        var audio: [URL] = []
        for i in 0..<4 {
            let url = historyDir.appendingPathComponent("\(UUID().uuidString).wav")
            try Data([0, 1, 2]).write(to: url)
            audio.append(url)
            seed.add(HistoryEntry(kind: .tts, text: "take \(i)", modelID: "m", voiceName: i == 3 ? "Heart" : nil,
                                  audioPath: url.path, createdAt: Date(timeIntervalSince1970: TimeInterval(1000 + i))))
        }
        try FileManager.default.removeItem(at: audio[1])
        seed.add(HistoryEntry(kind: .stt, text: "old transcript", modelID: "w", createdAt: Date(timeIntervalSince1970: 900)))
        seed.add(HistoryEntry(kind: .stt, text: "new transcript", modelID: "w", createdAt: Date(timeIntervalSince1970: 2000)))
        let orphan = historyDir.appendingPathComponent("orphan.wav")
        try Data([9]).write(to: orphan)
        let pruned = HistoryStore(indexURL: index)
        try expect(pruned.entries(of: .tts).map(\.text) == ["take 3", "take 2", "take 0"],
                   "Every playable take is kept, newest first: \(pruned.entries.map(\.text))")
        try expect(pruned.entries(of: .tts).allSatisfy(\.audioExists), "Kept takes stay playable")
        try expect(pruned.entries(of: .tts).first?.voiceName == "Heart", "Voice names persist")
        try expect(pruned.entries(of: .stt).map(\.text) == ["new transcript"], "Only the latest transcript is kept")
        try expect(!FileManager.default.fileExists(atPath: orphan.path), "Unreferenced audio deleted")
        try expect(AppSettings.saveToHistory, "Takes are always kept")
        pruned.delete(pruned.entries(of: .tts)[1])
        try expect(!FileManager.default.fileExists(atPath: audio[2].path), "Deleting a take deletes its audio")
        pruned.clear(kind: .tts)
        try expect(pruned.entries(of: .tts).isEmpty && !FileManager.default.fileExists(atPath: audio[3].path),
                   "Deleting all takes deletes their audio")
        try expect(pruned.entries(of: .stt).count == 1, "Deleting takes keeps the transcript")
        print("PASS: history keeps every take until deleted")

        let speech = SpeakSession()
        let take = speech.makeRequest(model: kokoro)
        let generated = pruned.addSpeech(id: take.id, text: take.text, modelID: take.modelID,
                                         voice: take.voice, speed: take.speed,
                                         result: TTSResult(audioURL: audio[0], sampleRate: 24000,
                                                           duration: 2, generationSeconds: 1))
        try expect(SpeakHistoryPane.Row.generating(take).id == SpeakHistoryPane.Row.complete(generated).id,
                   "Finishing a take keeps the same history row")
        try expect(speech.makeRequest(model: kokoro).id != take.id, "Repeated text gets a new row")
        print("PASS: history row identity")

        // An unreadable or missing index must never cost the user their audio.
        let fm = FileManager.default
        let brokenDir = historyDir.appendingPathComponent("broken", isDirectory: true)
        try fm.createDirectory(at: brokenDir, withIntermediateDirectories: true)
        let brokenIndex = brokenDir.appendingPathComponent("history.json")
        let latestTake = brokenDir.appendingPathComponent("\(UUID().uuidString).wav")
        try Data([1]).write(to: latestTake)
        try Data("[{\"kind\":\"tts\",\"audioPath\":\"\(latestTake.path)\"".utf8).write(to: brokenIndex)
        let recovered = HistoryStore(indexURL: brokenIndex)
        try expect(recovered.entries.isEmpty && fm.fileExists(atPath: latestTake.path), "Unreadable index deleted the latest take")
        let brokenFiles = try fm.contentsOfDirectory(atPath: brokenDir.path)
        try expect(brokenFiles.contains { $0.hasPrefix("history.corrupt-") },
                   "Unreadable index should be backed up")
        let newTake = brokenDir.appendingPathComponent("\(UUID().uuidString).wav")
        try Data([2]).write(to: newTake)
        recovered.add(HistoryEntry(kind: .tts, text: "new", modelID: "m", audioPath: newTake.path))
        let strayAfterRecovery = brokenDir.appendingPathComponent("stray.wav")
        try Data([3]).write(to: strayAfterRecovery)
        _ = HistoryStore(indexURL: brokenIndex)
        try expect(fm.fileExists(atPath: newTake.path), "New take deleted")
        try expect(fm.fileExists(atPath: latestTake.path), "Audio named by the backed-up index deleted on a later launch")
        try expect(!fm.fileExists(atPath: strayAfterRecovery.path), "Orphans are swept once the index is readable again")
        let missingDir = historyDir.appendingPathComponent("missing", isDirectory: true)
        try fm.createDirectory(at: missingDir, withIntermediateDirectories: true)
        let unindexed = missingDir.appendingPathComponent("take.wav")
        try Data([4]).write(to: unindexed)
        _ = HistoryStore(indexURL: missingDir.appendingPathComponent("history.json"))
        try expect(fm.fileExists(atPath: unindexed.path), "A missing index must not wipe audio")
        print("PASS: unreadable or missing history index keeps audio")
        try modelStateChecks()
    }

    /// Loaded-model sync, superseded loads and download completion, without a service.
    @MainActor
    static func modelStateChecks() throws {
        let app = AppState(backend: BackendManager())
        let savedTTS = app.selectedTTSModelID
        defer { app.selectedTTSModelID = savedTTS }

        // A stale /models/loaded response can't restore an ejected model, and an eject is never idle-unloading.
        app.applyLoadedSnapshot(["A"], version: app.beginLoadedSnapshot())
        try expect(app.loadedModelIDs == ["A"], "Snapshot applies")
        let stale = app.beginLoadedSnapshot()
        app.eject(modelID: "A")
        app.applyLoadedSnapshot(["A"], version: stale)
        try expect(app.loadedModelIDs.isEmpty, "Stale snapshot restored an ejected model")
        try expect(app.ejectedModelIDs == ["A"], "Eject intent recorded")
        app.applyLoadedSnapshot([], version: app.beginLoadedSnapshot())
        try expect(!app.idleUnloadedModelIDs.contains("A"), "Ejected model marked idle-unloaded")
        try expect(AppState.idleUnloaded(local: ["A", "B", "C"], service: ["C"], loading: [], ejected: ["A"]) == ["B"],
                   "Only models the service released on its own count as idle-unloaded")
        let older = app.beginLoadedSnapshot()
        let newer = app.beginLoadedSnapshot()
        app.applyLoadedSnapshot(["X"], version: newer)
        app.applyLoadedSnapshot([], version: older)
        try expect(app.loadedModelIDs == ["X"], "A superseded refresh overwrote a newer one")
        print("PASS: loaded-model sync ignores stale responses and keeps eject intent")

        // A load finishing after another pick is released, unless that model is still selected.
        app.selectedTTSModelID = "A"
        try expect(app.isSelectedForAnyTask("A"), "Selected model is kept")
        app.selectedTTSModelID = "B"
        try expect(!app.isSelectedForAnyTask("A"), "Superseded pick is released")
        try expect(app.isSelectedForAnyTask(app.selectedSTTModelID), "The other task's model is kept")
        print("PASS: superseded loads are released")

        // Each download finish is handled once, including one the start request itself reports.
        func job(_ id: String, _ status: DownloadStatus) -> DownloadJob {
            DownloadJob(id: id, modelId: "m/\(id)", status: status, error: status == .failed ? "boom" : nil)
        }
        app.lastError = nil
        app.applyDownloads([job("old", .failed)])
        try expect(app.lastError == nil, "Finished jobs from before launch aren't news")
        app.applyDownloads([job("old", .failed), job("fast", .failed)])  // poll beats the start response
        try expect(app.lastError == nil, "A listed job that was never seen running isn't handled yet")
        app.upsert(job("fast", .failed), reported: true)
        try expect(app.lastError?.contains("m/fast") == true, "A finish reported by the start request is handled")
        app.lastError = nil
        app.upsert(job("fast", .failed), reported: true)
        app.applyDownloads([job("old", .failed), job("fast", .failed)])
        try expect(app.lastError == nil, "A finish is handled only once")
        app.applyDownloads([job("slow", .downloading)])
        app.applyDownloads([job("slow", .failed)])
        try expect(app.lastError?.contains("m/slow") == true, "A running job's finish is handled")
        app.lastError = nil
        app.upsert(job("slow", .downloading), reported: true)
        try expect(app.downloads.first?.status == .failed && app.lastError == nil, "A late response revived a finished job")
        // Polling sees the job finished before its own start response (still "queued") arrives.
        app.applyDownloads([job("late", .failed)])
        try expect(app.lastError == nil, "Not handled before this app's start response")
        app.upsert(job("late", .queued), reported: true)
        try expect(app.downloads.first { $0.id == "late" }?.status == .failed, "The late start response kept the finish")
        try expect(app.lastError?.contains("m/late") == true, "The finish of this app's own job is handled")
        app.lastError = nil
        print("PASS: download finishes handled exactly once")

        // Ejecting a model while a generation runs: the generation finishing afterwards keeps the eject.
        app.applyLoadedSnapshot(["E"], version: app.beginLoadedSnapshot())
        let started = app.useToken
        app.eject(modelID: "E")
        app.noteLoaded("E", usedSince: started)
        try expect(!app.isLoaded("E") && app.ejectedModelIDs.contains("E"), "A request from before the eject cleared it")
        app.applyLoadedSnapshot([], version: app.beginLoadedSnapshot())
        try expect(!app.idleUnloadedModelIDs.contains("E"), "An ejected model must not reload automatically")
        app.applyLoadedSnapshot(["E"], version: app.beginLoadedSnapshot())  // loaded again elsewhere
        app.noteLoaded("E", usedSince: app.useToken)
        try expect(app.isLoaded("E") && !app.ejectedModelIDs.contains("E"), "A later use clears the eject")
        print("PASS: eject intent survives requests that started before it")
    }

    @MainActor
    static func main() async {
        do {
            try run()
            try await capabilityFetchChecks()
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }
}
