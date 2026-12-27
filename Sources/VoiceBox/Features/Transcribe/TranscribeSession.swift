import AppKit
import Combine
import Foundation
import SwiftUI

/// Languages for the speech-to-text language picker. An empty code means auto-detect.
enum TranscribeLanguage {
    static let autoTitle = "Auto-detect"

    /// Every language multilingual Whisper checkpoints accept (ISO 639-1 where one exists, as Whisper names them).
    static let whisperCodes: [String] = [
        "en", "zh", "de", "es", "ru", "ko", "fr", "ja", "pt", "tr", "pl", "ca", "nl", "ar", "sv", "it",
        "id", "hi", "fi", "vi", "he", "uk", "el", "ms", "cs", "ro", "da", "hu", "ta", "no", "th", "ur",
        "hr", "bg", "lt", "la", "mi", "ml", "cy", "sk", "te", "fa", "lv", "bn", "sr", "az", "sl", "kn",
        "et", "mk", "br", "eu", "is", "hy", "ne", "mn", "bs", "kk", "sq", "sw", "gl", "mr", "pa", "si",
        "km", "sn", "yo", "so", "af", "oc", "ka", "be", "tg", "sd", "gu", "am", "yi", "lo", "uz", "fo",
        "ht", "ps", "tk", "nn", "mt", "sa", "lb", "my", "bo", "tl", "mg", "as", "tt", "haw", "ln", "ha",
        "ba", "jw", "su",
    ]

    private static let overrides: [String: String] = [
        "zh": "Chinese", "jw": "Javanese", "haw": "Hawaiian", "no": "Norwegian", "nn": "Norwegian Nynorsk",
        "yue": "Cantonese", "multilingual": "Multilingual",
    ]

    /// "de" → "German"; nil or "" (auto-detect) → nil.
    static func name(for code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        let lower = code.lowercased()
        if let name = overrides[lower] { return name }
        let base = lower.split(separator: "-").first.map(String.init) ?? lower
        if let name = overrides[base] { return name }
        return Locale(identifier: "en").localizedString(forLanguageCode: base)?.capitalized ?? code.uppercased()
    }
}

/// Extra UserDefaults key owned by the Transcribe feature (not part of Core's `SettingsKey`).
enum TranscribeSettingsKey {
    static let translate = "sttTranslate"
}

/// Options captured when a transcription starts.
struct TranscribeOptions: Equatable {
    var language: String      // "" = auto
    var timestamps: Bool
    var translate: Bool
    /// Non-default model settings, sent as the `params` form field.
    var params: [String: ParamValue] = [:]
}

/// A requested run's options together with the model they were resolved for. Settings belong to one
/// model (Whisper's `num_beams` makes a CTC model answer 422), so if another model is selected by
/// the time inference starts, the options are resolved again for that model instead.
struct TranscribeRun {
    let modelID: String
    let options: TranscribeOptions
    /// Resolves the user's current choices for a model id.
    let resolve: @MainActor (String) -> TranscribeOptions

    @MainActor
    init(modelID: String, resolve: @escaping @MainActor (String) -> TranscribeOptions) {
        self.modelID = modelID
        self.options = resolve(modelID)
        self.resolve = resolve
    }

    /// The options to send with `modelID`.
    @MainActor
    func options(for modelID: String) -> TranscribeOptions {
        modelID == self.modelID ? options : resolve(modelID)
    }
}

/// State of the Transcribe screen. Lives as a shared instance so the current input and transcript
/// survive switching between tasks.
@MainActor
final class TranscribeSession: ObservableObject {
    static let shared = TranscribeSession()

    enum Phase: Equatable { case idle, preparing, transcribing }

    struct Input: Equatable {
        enum Kind { case recording, file }
        /// 16 kHz mono WAV (or original file if Core Audio couldn't decode it); used for upload and playback.
        let url: URL
        let displayName: String
        let kind: Kind
        let duration: Double?
        /// True when `url` is a temp file owned by this session.
        let isTemporary: Bool
        let createdAt: Date
    }

    struct Output {
        let result: TranscriptionResult
        let modelID: String
        let options: TranscribeOptions
        let inputURL: URL
    }

    @Published private(set) var input: Input?
    @Published private(set) var inputSamples: [Float] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var output: Output?
    @Published var errorMessage: String?
    @Published private(set) var transcribeStartedAt: Date?
    /// The model last seen loaded. If it's unloaded while idle, Transcribe reloads it instead of
    /// asking the user to pick it again.
    @Published private(set) var reloadableModelID: String?
    /// A run waiting for its model to finish loading.
    @Published private(set) var waitingForModel: TranscribeRun?

    /// Menu command waiting to be handled by the view (set even when the view isn't on screen yet,
    /// because menu commands switch to the Transcribe section and post in the same run loop turn).
    enum PendingAction: Equatable { case toggleRecording, openFile }
    @Published var pendingAction: PendingAction?

    private var task: Task<Void, Never>?
    private var currentRunID: UUID?
    private var prepareTask: Task<Void, Never>?
    private var prepareRunID: UUID?
    private var sampleTask: Task<Void, Never>?
    private var temporaryInputURL: URL?
    private var inputAccess: ScopedFileAccess?
    private var observers: [NSObjectProtocol] = []

    private let createdAt = Date()

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .voiceBoxToggleRecording, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pendingAction = .toggleRecording }
        })
        observers.append(center.addObserver(forName: .voiceBoxOpenAudioFile, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pendingAction = .openFile }
        })
        observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.deleteTemporaryInput() }
        })
    }

    deinit {
        task?.cancel()
        prepareTask?.cancel()
        sampleTask?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let temporaryInputURL { try? FileManager.default.removeItem(at: temporaryInputURL) }
    }

    /// Optional: call at app launch so menu commands issued before the Transcribe screen was ever
    /// shown are delivered through `pendingAction` (the view also has a key-event fallback).
    static func activate() {
        removeLeftoverTemporaryFiles()
        _ = shared
    }

    /// Deletes recordings and converted copies left behind by a previous run that didn't quit cleanly.
    /// Only safe at launch, before anything records or converts.
    static func removeLeftoverTemporaryFiles() {
        let fm = FileManager.default
        try? fm.removeItem(at: TranscribeAudioConverter.temporaryDirectory)
        let names = (try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)) ?? []
        for name in names where name.hasPrefix("voicebox-recording-") && name.hasSuffix(".wav") {
            try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent(name))
        }
    }

    private func deleteTemporaryInput() {
        if let temporaryInputURL { try? FileManager.default.removeItem(at: temporaryInputURL) }
        temporaryInputURL = nil
    }

    /// Fallback for the first appearance when the session was created by the view itself, after the menu
    /// command's notification had already been posted: infer the command from the triggering key event.
    func recoverLaunchCommandIfNeeded() {
        guard pendingAction == nil, Date().timeIntervalSince(createdAt) < 1,
              let event = NSApp.currentEvent, event.type == .keyDown,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "r": pendingAction = .toggleRecording
        case "o": pendingAction = .openFile
        default: break
        }
    }

    /// Why Transcribe can't run right now (shown as its tooltip), or nil when it can.
    func blockReason(app: AppState, isRecording: Bool) -> String? {
        if isRecording { return "Stop recording first" }
        switch phase {
        case .preparing: return "Getting the audio ready…"
        case .transcribing: return "Transcribing…"
        case .idle: break
        }
        if !app.isBackendReady { return "Waiting for the local LLM service" }
        let id = app.selectedSTTModelID
        if waitingForModel != nil || app.isLoadingModel(id) { return "Loading the model…" }
        if !app.isInstalled(id) || !(app.isLoaded(id) || app.canReloadAfterIdle(id)) { return "Select a model to load first" }
        if input == nil { return "Record or add an audio file first" }
        return nil
    }

    /// Transcribes with the selected model, first reloading it if it was unloaded while idle
    /// (the model chip shows the loading bar meanwhile).
    func transcribeOrReload(app: AppState, history: HistoryStore, run: TranscribeRun) {
        guard input != nil, phase == .idle, waitingForModel == nil else { return }
        let id = app.selectedSTTModelID
        if app.isLoaded(id) {
            transcribe(app: app, history: history, run: run)
            return
        }
        // Only a model the service released while idle reloads on its own; an ejected one doesn't.
        guard app.isInstalled(id), app.canReloadAfterIdle(id) else {
            errorMessage = app.installedSTTModels.isEmpty
                ? "Download a speech-to-text model first: choose Browse other models from the model menu."
                : "Select a model to load first."
            return
        }
        errorMessage = nil
        waitingForModel = run
        app.load(modelID: id)
        if !app.isLoadingModel(id) && !app.isLoaded(id) { waitingForModel = nil }
    }

    /// Call when the selected model's loaded/loading state changes: remembers loaded models and starts
    /// a run that was waiting for its model. A failed load is reported by AppState; the run is dropped.
    func modelStateChanged(app: AppState, history: HistoryStore) {
        let id = app.selectedSTTModelID
        if app.isLoaded(id) { reloadableModelID = id }
        guard let run = waitingForModel, !app.isLoadingModel(id) else { return }
        waitingForModel = nil
        if app.isLoaded(id) { transcribe(app: app, history: history, run: run) }
    }

    func canTranscribe(app: AppState, isRecording: Bool) -> Bool {
        blockReason(app: app, isRecording: isRecording) == nil
    }

    // MARK: Input

    /// Converts and loads an audio file as the current input.
    func loadFile(_ url: URL, player: AudioPlayer, then onReady: (() -> Void)? = nil) {
        guard url.isFileURL else { return }
        let access = ScopedFileAccess(url)
        guard TranscribeAudioConverter.isSupported(url) || TranscribeAudioConverter.duration(of: url) != nil else {
            errorMessage = TranscribeAudioConverter.ConversionError.unsupported(url.lastPathComponent).errorDescription
            return
        }
        prepareTask?.cancel()
        let runID = UUID()
        prepareRunID = runID
        errorMessage = nil
        phase = .preparing
        prepareTask = Task { [weak self] in
            defer {
                if self?.prepareRunID == runID {
                    self?.prepareTask = nil
                    self?.prepareRunID = nil
                    if self?.phase == .preparing { self?.phase = .idle }
                }
            }
            do {
                let prepared = try await TranscribeAudioConverter.prepare(url)
                guard !Task.isCancelled, let self, self.prepareRunID == runID else {
                    if prepared.isTemporary { try? FileManager.default.removeItem(at: prepared.url) }
                    return
                }
                self.setInput(Input(url: prepared.url, displayName: url.lastPathComponent, kind: .file,
                               duration: prepared.duration, isTemporary: prepared.isTemporary, createdAt: Date()),
                         player: player)
                self.inputAccess = prepared.isTemporary ? nil : access
                self.phase = .idle
                onReady?()
            } catch is CancellationError {
                // The current run's defer handles state; an older run must not reset a newer one.
            } catch {
                guard !Task.isCancelled, self?.prepareRunID == runID else { return }
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    /// Uses a finished microphone recording (already 16 kHz mono WAV) as the current input.
    func useRecording(_ url: URL, duration: Double, player: AudioPlayer) {
        prepareTask?.cancel()
        prepareTask = nil
        prepareRunID = nil
        phase = .idle
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h.mm a"
        setInput(Input(url: url, displayName: "Recording \(formatter.string(from: Date()))", kind: .recording,
                       duration: duration, isTemporary: true, createdAt: Date()),
                 player: player)
    }

    /// Clears the input and transcript.
    func reset(player: AudioPlayer) {
        cancel()
        prepareTask?.cancel()
        prepareTask = nil
        prepareRunID = nil
        phase = .idle
        output = nil
        releaseInput(player: player)
        errorMessage = nil
    }

    private func setInput(_ newInput: Input, player: AudioPlayer) {
        output = nil
        releaseInput(player: player)
        input = newInput
        temporaryInputURL = newInput.isTemporary ? newInput.url : nil
        inputSamples = []
        let url = newInput.url
        let created = newInput.createdAt
        sampleTask?.cancel()
        sampleTask = Task { [weak self] in
            let samples = await AudioPlayer.loadSamples(url: url, count: 160)
            guard !Task.isCancelled, let self, self.input?.createdAt == created else { return }
            self.inputSamples = samples
            self.sampleTask = nil
        }
    }

    private func releaseInput(player: AudioPlayer) {
        sampleTask?.cancel()
        sampleTask = nil
        inputAccess = nil
        guard let old = input else { return }
        if player.isCurrent(old.url) { player.stop() }
        if old.isTemporary {
            try? FileManager.default.removeItem(at: old.url)
        }
        input = nil
        temporaryInputURL = nil
        inputSamples = []
    }

    // MARK: Transcription

    func transcribe(app: AppState, history: HistoryStore, run: TranscribeRun) {
        guard let input, phase == .idle else { return }
        guard app.isBackendReady else {
            errorMessage = "VoiceBox is still getting ready. Try again in a moment."
            return
        }
        guard let model = app.selectedSTTModel, app.isInstalled(model.id) else {
            errorMessage = "Select a speech-to-text model first."
            return
        }
        errorMessage = nil
        phase = .transcribing
        transcribeStartedAt = Date()
        let api = app.api
        let modelID = model.id
        let options = run.options(for: modelID)
        let inputURL = input.url
        let saveToHistory = AppSettings.saveToHistory

        let runID = UUID()
        currentRunID = runID
        task = Task { [weak self] in
            defer {
                // A cancelled run may finish after a newer one started; only the current run resets state.
                if self?.currentRunID == runID {
                    self?.phase = .idle
                    self?.transcribeStartedAt = nil
                    self?.task = nil
                    self?.currentRunID = nil
                }
            }
            do {
                let result = try await api.transcribe(
                    fileURL: inputURL,
                    modelID: modelID,
                    language: options.language.isEmpty ? nil : options.language,
                    timestamps: options.timestamps,
                    task: options.translate ? .translate : .transcribe,
                    params: options.params.isEmpty ? nil : options.params)
                try Task.checkCancellation()
                guard let self, self.currentRunID == runID else { return }
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    self.errorMessage = "No speech was detected in this audio."
                } else if saveToHistory {
                    // Text only: copying the audio would pile up files in app support.
                    _ = history.addTranscription(text: text, modelID: modelID, audioURL: nil, result: result)
                }
                self.output = Output(result: result, modelID: modelID, options: options, inputURL: inputURL)
            } catch is CancellationError {
                // User cancelled; keep the previous state.
            } catch {
                guard !Task.isCancelled, self?.currentRunID == runID else { return }
                self?.errorMessage = Self.friendlyMessage(for: error)
            }
        }
    }

    /// Plain-language message for a failed transcription.
    static func friendlyMessage(for error: Error) -> String {
        switch error as? APIError {
        case .backendUnavailable?, .transport?:
            return "Couldn't reach the local service. Try again in a moment."
        case .server(let status, let message)?:
            if status == 409 { return "This model isn't downloaded anymore. Pick another model." }
            if status == 400 || status == 422, !message.isEmpty { return message }
            return "Couldn't transcribe this audio. Try again, or pick a different model."
        case .invalidResponse?, .decoding?:
            return "Something went wrong reading the transcript. Try again."
        case nil:
            return error.localizedDescription
        }
    }

    func cancel() {
        waitingForModel = nil
        task?.cancel()
        task = nil
        if currentRunID != nil {
            currentRunID = nil
            phase = .idle
            transcribeStartedAt = nil
        }
    }
}

/// Balance imported-file access on success, conversion failure, cancellation and deallocation.
private final class ScopedFileAccess {
    private let url: URL
    private let isScoped: Bool
    init(_ url: URL) {
        self.url = url
        isScoped = url.startAccessingSecurityScopedResource()
    }
    deinit { if isScoped { url.stopAccessingSecurityScopedResource() } }
}
