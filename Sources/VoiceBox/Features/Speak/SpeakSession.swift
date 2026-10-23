import AppKit
import Foundation
import SwiftUI

/// State of the Speak screen. A single shared instance survives sidebar navigation, so the
/// draft text, the latest result and an in-flight generation are kept when the user switches screens.
@MainActor
final class SpeakSession: ObservableObject {
    static let shared = SpeakSession()

    /// What the Generate button is doing right now.
    enum Phase: Equatable {
        case idle
        /// First request for a model since the engine started: weights are being loaded.
        case loadingModel
        case generating

        var isBusy: Bool { self != .idle }

        var title: String {
            switch self {
            case .idle: return "Generate"
            case .loadingModel: return "Loading model…"
            case .generating: return "Generating…"
            }
        }
    }

    /// Parameters of one synthesis request (kept so a result can be regenerated exactly).
    struct Request: Equatable {
        var text: String
        var modelID: String
        var modelName: String
        var voice: String?
        var voiceName: String?
        var speed: Double
        var language: String?
    }

    struct Generation: Identifiable, Equatable {
        let id = UUID()
        let request: Request
        let result: TTSResult
        let historyID: UUID?
        let createdAt = Date()

        /// How many seconds of audio were produced per second of compute.
        var realtimeFactor: Double? {
            guard result.generationSeconds > 0.01 else { return nil }
            return result.duration / result.generationSeconds
        }
    }

    struct ErrorState: Equatable {
        var message: String
        /// The error is about a missing/unsupported model; offer a jump to the Models screen.
        var suggestsModels: Bool = false
    }

    /// Backend rejects longer input with 413.
    static let maxCharacters = 100_000
    /// Speed range supported by the UI (engines time-stretch outside their native range).
    static let speedRange: ClosedRange<Double> = 0.5...2.0

    // MARK: Published state

    @Published var text: String = ""
    @Published var speed: Double = AppSettings.defaultSpeed
    /// Per-model language override (only for multilingual models without voices). nil = automatic.
    @Published var languageByModel: [String: String] = [:]
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var phaseStartedAt: Date?
    @Published private(set) var latest: Generation?
    @Published var error: ErrorState?
    @Published private(set) var voicesByModel: [String: VoicesResponse] = [:]
    @Published private(set) var voiceLoadFailures: Set<String> = []
    @Published private(set) var loadingVoices: Set<String> = []
    @Published private var selectedVoiceByModel: [String: String] = [:]

    /// Models the engine has (most likely) loaded, oldest first. The backend keeps at most two.
    private var warmModels: [String] = []
    private static let engineCacheSize = 2
    private var generationTask: Task<Void, Never>?

    private init() {}

    // MARK: - Derived

    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var characterCount: Int { text.count }
    var isOverLimit: Bool { characterCount > Self.maxCharacters }

    /// Rough spoken duration of the current text at the current speed (~150 words per minute).
    var estimatedDuration: TimeInterval {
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

    func isWarm(_ modelID: String) -> Bool { warmModels.contains(modelID) }

    /// Forget which models are loaded (e.g. after the engine restarted).
    func resetWarmModels() { warmModels.removeAll() }

    // MARK: - Voices

    func voices(for modelID: String) -> [VoiceInfo] { voicesByModel[modelID]?.voices ?? [] }

    func hasLoadedVoices(for modelID: String) -> Bool { voicesByModel[modelID] != nil }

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
            voiceLoadFailures.insert(modelID)
        }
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

    func makeRequest(model: ModelInfo) -> Request {
        let voice = selectedVoice(for: model.id)
        return Request(text: trimmedText, modelID: model.id, modelName: model.name,
                       voice: voice?.id, voiceName: voice?.name,
                       speed: (speed * 100).rounded() / 100, language: language(for: model))
    }

    func canGenerate(app: AppState) -> Bool {
        !phase.isBusy && app.isBackendReady && !trimmedText.isEmpty && !isOverLimit
            && app.selectedTTSModel.map { app.isInstalled($0.id) } == true
    }

    func generate(app: AppState, history: HistoryStore, player: AudioPlayer) {
        guard canGenerate(app: app), let model = app.selectedTTSModel else { return }
        run(makeRequest(model: model), app: app, history: history, player: player)
    }

    /// Re-runs the request that produced the latest result (same text, model, voice and speed).
    func regenerate(app: AppState, history: HistoryStore, player: AudioPlayer) {
        guard let request = latest?.request, !phase.isBusy, app.isBackendReady else { return }
        guard app.isInstalled(request.modelID) else {
            error = ErrorState(message: "\(request.modelName) is no longer installed.", suggestsModels: true)
            return
        }
        run(request, app: app, history: history, player: player)
    }

    func cancel() {
        generationTask?.cancel()
        generationTask = nil
        setPhase(.idle)
    }

    private func run(_ request: Request, app: AppState, history: HistoryStore, player: AudioPlayer) {
        error = nil
        setPhase(isWarm(request.modelID) ? .generating : .loadingModel)
        let saveToHistory = AppSettings.saveToHistory
        let destination: URL = saveToHistory
            ? history.directory.appendingPathComponent("\(UUID().uuidString).wav")
            : FileManager.default.temporaryDirectory.appendingPathComponent("VoiceBox-\(UUID().uuidString).wav")
        AppPaths.ensureDirectory(destination.deletingLastPathComponent())
        let api = app.api

        generationTask = Task { [weak self] in
            do {
                let result = try await api.synthesize(modelID: request.modelID, text: request.text,
                                                      voice: request.voice, speed: request.speed,
                                                      language: request.language, destination: destination)
                guard let self, !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: destination)
                    return
                }
                self.markWarm(request.modelID)
                var historyID: UUID?
                if saveToHistory {
                    historyID = history.addSpeech(text: request.text, modelID: request.modelID,
                                                  voice: request.voice, speed: request.speed, result: result).id
                }
                if let old = self.latest, old.historyID == nil, old.result.audioURL != result.audioURL {
                    // Unsaved temp output from the previous run is no longer reachable.
                    if player.isCurrent(old.result.audioURL) { player.stop() }
                    try? FileManager.default.removeItem(at: old.result.audioURL)
                }
                withAnimation(Theme.Animation.standard) {
                    self.latest = Generation(request: request, result: result, historyID: historyID)
                }
                if AppSettings.autoplay {
                    player.stop()
                    player.play(result.audioURL)
                } else {
                    player.stop()
                    player.load(result.audioURL)
                }
                self.setPhase(.idle)
            } catch {
                // A cancelled run was already reset by `cancel()`; a newer run may own the state now.
                guard let self, !Task.isCancelled, !(error is CancellationError) else { return }
                self.setPhase(.idle)
                self.error = Self.errorState(for: error, modelName: request.modelName)
            }
            if !Task.isCancelled { self?.generationTask = nil }
        }
    }

    private func setPhase(_ newPhase: Phase) {
        guard phase != newPhase else { return }
        phase = newPhase
        phaseStartedAt = newPhase.isBusy ? Date() : nil
    }

    private func markWarm(_ modelID: String) {
        warmModels.removeAll { $0 == modelID }
        warmModels.append(modelID)
        if warmModels.count > Self.engineCacheSize { warmModels.removeFirst(warmModels.count - Self.engineCacheSize) }
    }

    private static func errorState(for error: Error, modelName: String) -> ErrorState {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if case .server(let status, _) = error as? APIError {
            switch status {
            case 409:
                return ErrorState(message: "\(modelName) isn't installed. Download it from the Models screen.",
                                  suggestsModels: true)
            case 413:
                return ErrorState(message: "The text is too long. Keep it under \(maxCharacters.formatted()) characters.")
            case 400, 422:
                return ErrorState(message: "\(modelName) couldn't speak this text: \(message)")
            default:
                break
            }
        }
        return ErrorState(message: "Generation failed: \(message)")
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
