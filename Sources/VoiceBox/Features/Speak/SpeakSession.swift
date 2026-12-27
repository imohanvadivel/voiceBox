import AppKit
import Foundation
import SwiftUI

/// State of the text-to-speech panel. A single shared instance survives switching tasks, so the
/// draft text and an in-flight generation are kept when the user switches. Finished takes live in
/// `HistoryStore`, which the history pane lists.
@MainActor
final class SpeakSession: ObservableObject {
    static let shared = SpeakSession()

    /// What a generation is doing right now. Models are normally loaded from the model chip first;
    /// `.loadingModel` covers a model the service released while idle, which Generate reloads itself.
    enum Phase: Equatable {
        case idle
        case loadingModel
        case generating

        var isBusy: Bool { self != .idle }
    }

    /// Parameters of one synthesis request.
    struct Request: Equatable {
        var text: String
        var modelID: String
        var modelName: String
        var voice: String?
        var voiceName: String?
        var speed: Double
        var language: String?
        /// Non-default model settings sent as `params` (never includes `speed`).
        var params: [String: ParamValue] = [:]
    }

    struct ErrorState: Equatable {
        var message: String
        /// The error is about a missing/unsupported model; offer to browse models.
        var suggestsModels: Bool = false
    }

    /// Backend rejects longer input with 413.
    static let maxCharacters = 100_000
    /// Speed range supported by the UI (engines time-stretch outside their native range).
    static let speedRange: ClosedRange<Double> = 0.5...2.0
    /// Steps offered by the speed menu.
    static let speedSteps: [Double] = [0.5, 0.75, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0]
    /// Settings the request carries as top-level fields, so they're never repeated in `params`.
    static let topLevelParamIDs: Set<String> = ["speed"]

    // MARK: Published state

    @Published var text: String = SpeakSamples.starter {
        didSet {
            if !isUpdatingStarterPassage, text != oldValue { hasEditedText = true }
        }
    }
    /// Speed picked per model in the strip (mirrors UserDefaults so views refresh); see `speed(for:capabilities:)`.
    @Published private var speedByModel = BoundedCache<String, Double>(capacity: 32)
    /// Per-model language override (only for multilingual models without voices). nil = automatic.
    @Published var languageByModel = BoundedCache<String, String>(capacity: 32)
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var phaseStartedAt: Date?
    @Published var error: ErrorState?
    @Published private(set) var voicesByModel = BoundedCache<String, VoicesResponse>(capacity: 32)
    @Published private(set) var voiceLoadFailures: Set<String> = []
    @Published private(set) var loadingVoices: Set<String> = []
    @Published private var selectedVoiceByModel = BoundedCache<String, String>(capacity: 32)

    /// The request being generated right now (drives the animated placeholder waveform).
    @Published private(set) var pending: Request?
    /// Rough wall-clock estimate for the pending generation, used to animate its progress.
    /// The backend doesn't stream progress, so this is derived from past real-time factors.
    @Published private(set) var expectedGenerationSeconds: Double = 0
    /// Audio-seconds produced per compute-second, per model (learned from completed runs).
    private var realtimeFactorByModel: [String: Double] = [:]
    private static let defaultRealtimeFactor = 2.0

    private var generationTask: Task<Void, Never>?
    private var hasEditedText = false
    private var isUpdatingStarterPassage = false

    init() {}

    deinit { generationTask?.cancel() }

    /// Follows the selected model and voice while the text is untouched: their first sample, or the
    /// neutral starter when there's no model, the service isn't ready or the model has no samples.
    func updateStarterPassage(with capabilities: ModelCapabilities?) {
        guard !hasEditedText else { return }
        isUpdatingStarterPassage = true
        defer { isUpdatingStarterPassage = false }
        text = capabilities?.samples.first?.text ?? SpeakSamples.starter
        hasEditedText = false
    }

    /// Replaces the text with a sample. The editor applies it through the text system, so ⌘Z restores
    /// the previous text. A picked sample counts as the user's text (model changes won't replace it).
    func applySample(_ sample: ModelCapabilities.Sample) {
        useText(sample.text)
    }

    /// Puts text (a sample, or an earlier take's) in the editor as the user's own.
    func useText(_ newText: String) {
        text = newText
        hasEditedText = true
    }

    /// The text is still the automatic starter (or a model's first sample).
    var isStarterText: Bool { !hasEditedText }

    // MARK: - Derived

    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var characterCount: Int { text.count }
    var isOverLimit: Bool { characterCount > Self.maxCharacters }

    /// Rough spoken duration of the current text at `speed` (~150 words per minute).
    func estimatedDuration(speed: Double) -> TimeInterval {
        Self.estimateDuration(for: text, speed: speed)
    }

    static func estimateDuration(for text: String, speed: Double) -> TimeInterval {
        var words = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in
            words += 1
        }
        guard words > 0 else { return 0 }
        // Sentence breaks add small pauses.
        let pauses = text.filter { ".!?;:\n".contains($0) }.count
        return (Double(words) / 2.5 + Double(pauses) * 0.25) / max(speed, 0.1)
    }

    // MARK: - Voices

    func voices(for modelID: String) -> [VoiceInfo] { voicesByModel[modelID]?.voices ?? [] }

    /// The voice that will be used for a model: the user's choice, else the model default, else the first voice.
    func selectedVoice(for modelID: String) -> VoiceInfo? {
        let list = voices(for: modelID)
        guard !list.isEmpty else { return nil }
        let wanted = selectedVoiceByModel[modelID] ?? AppSettings.selectedVoice(for: modelID)
        if let wanted, let match = list.first(where: { $0.id == wanted }) { return match }
        if let def = voicesByModel[modelID]?.default, let match = list.first(where: { $0.id == def }) { return match }
        return list.first
    }

    func selectVoice(_ voice: VoiceInfo, for modelID: String) {
        selectedVoiceByModel[modelID] = voice.id
        AppSettings.setSelectedVoice(voice.id, for: modelID)
    }

    /// Fetches the voice list for a model once (cheap: the backend doesn't load weights for this).
    func loadVoicesIfNeeded(modelID: String, api: APIClient, force: Bool = false) async {
        if !force, voicesByModel[modelID] != nil { return }
        guard !loadingVoices.contains(modelID) else { return }
        loadingVoices.insert(modelID)
        defer { loadingVoices.remove(modelID) }
        do {
            let response = try await api.voices(modelID: modelID)
            voicesByModel[modelID] = response
            voiceLoadFailures.remove(modelID)
        } catch is CancellationError {
            return
        } catch {
            if voiceLoadFailures.count >= 32, let oldest = voiceLoadFailures.first {
                voiceLoadFailures.remove(oldest)
            }
            voiceLoadFailures.insert(modelID)
        }
    }

    // MARK: - Speed

    /// The speed a request for `modelID` uses: the speed picked for that model, else the Default
    /// speed setting, within the model's range. A model whose settings have no speed (e.g. MusicGen)
    /// always gets 1×, so a speed picked elsewhere never time-stretches it. Without capabilities
    /// (an older service) the built-in 0.5–2× range applies.
    func speed(for modelID: String, capabilities: ModelCapabilities?) -> Double {
        let param = capabilities?.parameter("speed")
        if capabilities != nil, param == nil { return 1 }
        let picked = speedByModel[modelID] ?? AppSettings.speed(for: modelID) ?? AppSettings.defaultSpeed
        let lower = param?.min ?? Self.speedRange.lowerBound
        let upper = max(param?.max ?? Self.speedRange.upperBound, lower)
        return (min(max(picked, lower), upper) * 100).rounded() / 100
    }

    /// Remembers the speed picked for one model.
    func setSpeed(_ speed: Double, for modelID: String) {
        speedByModel[modelID] = speed
        AppSettings.setSpeed(speed, for: modelID)
    }

    // MARK: - Language

    /// Language choices offered for a model, or empty when the language is implied (voices) or fixed.
    func languageOptions(for model: ModelInfo?) -> [String] {
        guard let model else { return [] }
        if !voices(for: model.id).isEmpty { return [] }
        let langs = (model.languages ?? []).filter { $0.lowercased() != "multilingual" && !$0.isEmpty }
        return langs.count > 1 ? langs : []
    }

    func language(for model: ModelInfo?) -> String? {
        guard let model, let lang = languageByModel[model.id], languageOptions(for: model).contains(lang) else { return nil }
        return lang
    }

    // MARK: - Generation

    /// The request for `model`, with its own speed (see `speed(for:capabilities:)`). With its
    /// capabilities known, the remembered non-default settings are attached; without them no
    /// `params` are sent.
    func makeRequest(model: ModelInfo, capabilities: ModelCapabilities? = nil,
                     params: ModelParamStore? = nil) -> Request {
        let params = params ?? .shared
        let voice = selectedVoice(for: model.id)
        let speed = speed(for: model.id, capabilities: capabilities)
        let extra = capabilities.map {
            params.requestParams(schema: $0.parameters, modelID: model.id, excluding: Self.topLevelParamIDs)
        } ?? [:]
        return Request(text: trimmedText, modelID: model.id, modelName: model.name,
                       voice: voice?.id, voiceName: voice?.name,
                       speed: speed, language: language(for: model), params: extra)
    }

    /// Generate is enabled only once the selected model is installed *and* loaded into memory
    /// (or was loaded and then released by the service while idle; see `Self.canReload`).
    func canGenerate(app: AppState) -> Bool {
        let id = app.selectedTTSModelID
        return !phase.isBusy && app.isBackendReady && !trimmedText.isEmpty && !isOverLimit
            && app.isInstalled(id) && !app.isLoadingModel(id)
            && (app.isLoaded(id) || Self.canReload(id, app: app))
    }

    /// A model that was loaded, then released automatically while idle, is reloaded transparently
    /// by Generate (the model chip shows its loading bar meanwhile).
    static func canReload(_ id: String, app: AppState) -> Bool { app.canReloadAfterIdle(id) }

    func generate(app: AppState, history: HistoryStore, player: AudioPlayer, capabilities: ModelCapabilities? = nil) {
        guard canGenerate(app: app), let model = app.selectedTTSModel else { return }
        run(makeRequest(model: model, capabilities: capabilities), app: app, history: history, player: player)
    }

    // MARK: - Takes

    /// Deletes a take's audio and history entry, stopping it first if it's playing.
    func delete(_ entry: HistoryEntry, history: HistoryStore, player: AudioPlayer) {
        if player.isCurrent(entry.audioURL) { player.stop() }
        withAnimation(Theme.Animation.standard) { history.delete(entry) }
    }

    /// Deletes every speech take.
    func deleteAllTakes(history: HistoryStore, player: AudioPlayer) {
        if history.entries(of: .tts).contains(where: { player.isCurrent($0.audioURL) }) { player.stop() }
        withAnimation(Theme.Animation.standard) { history.clear(kind: .tts) }
    }

    func cancel() {
        generationTask?.cancel()
        generationTask = nil
        setPhase(.idle)
    }

    private func run(_ request: Request, app: AppState, history: HistoryStore, player: AudioPlayer) {
        error = nil
        pending = request
        let audioEstimate = max(Self.estimateDuration(for: request.text, speed: request.speed), 1)
        let factor = realtimeFactorByModel[request.modelID] ?? Self.defaultRealtimeFactor
        expectedGenerationSeconds = max(audioEstimate / max(factor, 0.05), 1)
        let needsLoad = !app.isLoaded(request.modelID)
        setPhase(needsLoad ? .loadingModel : .generating)
        let saveToHistory = AppSettings.saveToHistory
        let destination: URL = saveToHistory
            ? history.directory.appendingPathComponent("\(UUID().uuidString).wav")
            : FileManager.default.temporaryDirectory.appendingPathComponent("VoiceBox-\(UUID().uuidString).wav")
        AppPaths.ensureDirectory(destination.deletingLastPathComponent())
        let api = app.api
        let useToken = app.useToken

        generationTask = Task { [weak self] in
            do {
                if needsLoad {
                    // AppState drives the chip's loading bar and reports a failed load itself.
                    app.load(modelID: request.modelID)
                    while app.isLoadingModel(request.modelID) {
                        try await Task.sleep(nanoseconds: 100_000_000)
                    }
                    guard let self, !Task.isCancelled else { return }
                    guard app.isLoaded(request.modelID) else {
                        self.setPhase(.idle)
                        return
                    }
                    self.setPhase(.generating)
                }
                let result = try await api.synthesize(modelID: request.modelID, text: request.text,
                                                      voice: request.voice, speed: request.speed,
                                                      language: request.language,
                                                      params: request.params.isEmpty ? nil : request.params,
                                                      destination: destination)
                guard let self, !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: destination)
                    return
                }
                app.noteLoaded(request.modelID, usedSince: useToken)
                if result.generationSeconds > 0.05, result.duration > 0 {
                    self.realtimeFactorByModel[request.modelID] = result.duration / result.generationSeconds
                }
                player.stop()
                if AppSettings.autoplay { player.play(result.audioURL) } else { player.load(result.audioURL) }
                // The new take slides in at the top of the history pane, replacing the pending row.
                withAnimation(Theme.Animation.standard) {
                    if saveToHistory {
                        history.addSpeech(text: request.text, modelID: request.modelID, voice: request.voice,
                                          voiceName: request.voiceName, speed: request.speed, result: result)
                    }
                    self.setPhase(.idle)
                }
            } catch {
                // A cancelled run was already reset by `cancel()`; a newer run may own the state now.
                guard let self, !Task.isCancelled, !(error is CancellationError) else { return }
                self.setPhase(.idle)
                self.error = Self.errorState(for: error, modelName: request.modelName)
            }
            if !Task.isCancelled { self?.generationTask = nil }
        }
    }

    /// `phaseStartedAt` restarts on every phase, so the progress estimate starts once audio
    /// generation does (not while the model loads).
    private func setPhase(_ newPhase: Phase) {
        if !newPhase.isBusy { pending = nil }
        guard phase != newPhase else { return }
        phase = newPhase
        phaseStartedAt = newPhase.isBusy ? Date() : nil
    }

    /// Plain-language error for the banner (no service or engine jargon).
    static func errorState(for error: Error, modelName: String) -> ErrorState {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        switch error as? APIError {
        case .backendUnavailable?:
            return ErrorState(message: "VoiceBox isn't ready yet. Try again in a moment.")
        case .server(let status, let detail)?:
            switch status {
            case 409:
                return ErrorState(message: "\(modelName) isn't downloaded. Download it again or pick another model.",
                                  suggestsModels: true)
            case 413:
                return ErrorState(message: "The text is too long. Keep it under \(maxCharacters.formatted()) characters.")
            case 400, 422:
                return ErrorState(message: detail)
            default:
                return ErrorState(message: "Couldn't generate speech. \(cleanDetail(detail))")
            }
        default:
            return ErrorState(message: "Couldn't generate speech. \(message)")
        }
    }

    /// First line of a server message without its generic prefix, e.g.
    /// "Speech generation failed: out of memory" → "Out of memory."
    private static func cleanDetail(_ detail: String) -> String {
        var line = detail.components(separatedBy: .newlines).first ?? detail
        let prefix = "Speech generation failed:"
        if line.hasPrefix(prefix) { line = String(line.dropFirst(prefix.count)) }
        line = line.trimmingCharacters(in: .whitespaces)
        guard let first = line.first else { return "Try again." }
        line = first.uppercased() + line.dropFirst()
        if line.count > 200 { line = String(line.prefix(200)) + "…" }
        return line.hasSuffix(".") || line.hasSuffix("…") ? line : line + "."
    }

    /// Fraction (0…0.97) of an in-flight generation to display, from elapsed vs. expected time.
    /// Linear up to 85% of the estimate, then an exponential approach toward 97%, so the bar keeps
    /// moving but never claims completion before the audio arrives.
    nonisolated static func estimatedProgress(elapsed: TimeInterval, expected: TimeInterval) -> Double {
        let expected = max(expected, 0.5)
        let linear = max(elapsed, 0) / expected * 0.85
        if linear <= 0.85 { return max(linear, 0.02) }
        let over = elapsed - expected
        return 0.85 + 0.12 * (1 - exp(-over / expected))
    }

    // MARK: - Export

    /// Suggested file name for exporting a generation, derived from the first words of its text.
    static func suggestedFileName(for text: String) -> String {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).prefix(6).joined(separator: " ")
        let cleaned = words.components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|")).joined()
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        return (cleaned.isEmpty ? "Speech" : String(cleaned.prefix(60))) + ".wav"
    }
}
