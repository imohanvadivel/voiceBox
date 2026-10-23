import AppKit
import Combine
import Foundation
import SwiftUI

/// Common languages offered in the language picker. Empty code means auto-detect.
struct TranscribeLanguage: Identifiable, Hashable {
    let code: String
    let name: String
    var id: String { code }

    static let auto = TranscribeLanguage(code: "", name: "Auto-detect")

    static let common: [TranscribeLanguage] = [
        .init(code: "en", name: "English"),
        .init(code: "es", name: "Spanish"),
        .init(code: "fr", name: "French"),
        .init(code: "de", name: "German"),
        .init(code: "it", name: "Italian"),
        .init(code: "pt", name: "Portuguese"),
        .init(code: "nl", name: "Dutch"),
        .init(code: "sv", name: "Swedish"),
        .init(code: "pl", name: "Polish"),
        .init(code: "uk", name: "Ukrainian"),
        .init(code: "ru", name: "Russian"),
        .init(code: "tr", name: "Turkish"),
        .init(code: "ar", name: "Arabic"),
        .init(code: "hi", name: "Hindi"),
        .init(code: "zh", name: "Chinese"),
        .init(code: "ja", name: "Japanese"),
        .init(code: "ko", name: "Korean"),
        .init(code: "vi", name: "Vietnamese"),
        .init(code: "id", name: "Indonesian"),
    ]

    static func name(for code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        let base = code.lowercased().split(separator: "-").first.map(String.init) ?? code
        if let known = common.first(where: { $0.code == base }) { return known.name }
        return Locale.current.localizedString(forLanguageCode: base) ?? code.uppercased()
    }
}

/// Extra UserDefaults key owned by the Transcribe feature (not part of Core's `SettingsKey`).
enum TranscribeSettingsKey {
    static let translate = "sttTranslate"
    static let resultMode = "sttResultMode"
}

/// Options captured when a transcription starts.
struct TranscribeOptions: Equatable {
    var language: String      // "" = auto
    var timestamps: Bool
    var translate: Bool
}

/// State of the Transcribe screen. Lives as a shared instance so the current input and transcript
/// survive switching sidebar sections.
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
        var historyEntryID: UUID?
    }

    @Published private(set) var input: Input?
    @Published private(set) var inputSamples: [Float] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var output: Output?
    @Published var errorMessage: String?
    @Published private(set) var transcribeStartedAt: Date?

    /// Menu command waiting to be handled by the view (set even when the view isn't on screen yet,
    /// because menu commands switch to the Transcribe section and post in the same run loop turn).
    enum PendingAction: Equatable { case toggleRecording, openFile }
    @Published var pendingAction: PendingAction?

    private var task: Task<Void, Never>?
    private var currentRunID: UUID?
    private var prepareTask: Task<Void, Never>?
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
    }

    /// Optional: call at app launch so menu commands issued before the Transcribe screen was ever
    /// shown are delivered through `pendingAction` (the view also has a key-event fallback).
    static func activate() { _ = shared }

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

    var isBusy: Bool { phase != .idle }

    // MARK: Input

    /// Converts and loads an audio file as the current input.
    func loadFile(_ url: URL, player: AudioPlayer, then onReady: (() -> Void)? = nil) {
        guard url.isFileURL else { return }
        guard TranscribeAudioConverter.isSupported(url) || TranscribeAudioConverter.duration(of: url) != nil else {
            errorMessage = TranscribeAudioConverter.ConversionError.unsupported(url.lastPathComponent).errorDescription
            return
        }
        prepareTask?.cancel()
        errorMessage = nil
        phase = .preparing
        prepareTask = Task {
            do {
                let prepared = try await TranscribeAudioConverter.prepare(url)
                guard !Task.isCancelled else {
                    if prepared.isTemporary { try? FileManager.default.removeItem(at: prepared.url) }
                    return
                }
                setInput(Input(url: prepared.url, displayName: url.lastPathComponent, kind: .file,
                               duration: prepared.duration, isTemporary: prepared.isTemporary, createdAt: Date()),
                         player: player)
                phase = .idle
                onReady?()
            } catch is CancellationError {
                phase = .idle
            } catch {
                errorMessage = error.localizedDescription
                phase = .idle
            }
        }
    }

    /// Uses a finished microphone recording (already 16 kHz mono WAV) as the current input.
    func useRecording(_ url: URL, duration: Double, player: AudioPlayer) {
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
        phase = .idle
        output = nil
        releaseInput(player: player)
        errorMessage = nil
    }

    private func setInput(_ newInput: Input, player: AudioPlayer) {
        output = nil
        releaseInput(player: player)
        input = newInput
        inputSamples = []
        let url = newInput.url
        Task {
            let samples = await AudioPlayer.loadSamples(url: url, count: 160)
            if self.input?.url == url { self.inputSamples = samples }
        }
    }

    private func releaseInput(player: AudioPlayer) {
        guard let old = input else { return }
        if player.isCurrent(old.url) { player.stop() }
        if old.isTemporary {
            try? FileManager.default.removeItem(at: old.url)
        }
        input = nil
        inputSamples = []
    }

    // MARK: Transcription

    func transcribe(app: AppState, history: HistoryStore, options: TranscribeOptions) {
        guard let input, phase == .idle else { return }
        guard app.isBackendReady else {
            errorMessage = "The engine isn't running yet. It will be ready in a moment."
            return
        }
        guard let model = app.selectedSTTModel, app.isInstalled(model.id) else {
            errorMessage = "Download a speech-to-text model first."
            return
        }
        errorMessage = nil
        phase = .transcribing
        transcribeStartedAt = Date()
        let api = app.api
        let modelID = model.id
        let inputURL = input.url
        let saveToHistory = AppSettings.saveToHistory

        let runID = UUID()
        currentRunID = runID
        task = Task {
            defer {
                // A cancelled run may finish after a newer one started; only the current run resets state.
                if self.currentRunID == runID {
                    self.phase = .idle
                    self.transcribeStartedAt = nil
                    self.task = nil
                    self.currentRunID = nil
                }
            }
            do {
                let result = try await api.transcribe(
                    fileURL: inputURL,
                    modelID: modelID,
                    language: options.language.isEmpty ? nil : options.language,
                    timestamps: options.timestamps,
                    task: options.translate ? .translate : .transcribe)
                try Task.checkCancellation()
                var newOutput = Output(result: result, modelID: modelID, options: options, inputURL: inputURL)
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    self.errorMessage = "No speech was detected in this audio."
                } else if saveToHistory {
                    let entry = history.addTranscription(text: text, modelID: modelID, audioURL: inputURL, result: result)
                    newOutput.historyEntryID = entry.id
                }
                self.output = newOutput
            } catch is CancellationError {
                // User cancelled; keep the previous state.
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if currentRunID != nil {
            currentRunID = nil
            phase = .idle
            transcribeStartedAt = nil
        }
    }
}
