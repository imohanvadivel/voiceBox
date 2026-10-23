import Combine
import Foundation

enum HistoryKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case tts
    case stt

    var id: String { rawValue }
    var label: String { self == .tts ? "Speech" : "Transcription" }
    var symbol: String { self == .tts ? "waveform" : "text.quote" }
}

struct HistoryEntry: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var kind: HistoryKind
    var text: String
    var modelID: String
    var voice: String?
    /// Absolute path to the audio file. TTS audio lives in the history dir; STT may point to a copied recording.
    var audioPath: String?
    var createdAt: Date
    var duration: Double?
    /// Optional extra info (e.g. detected language for STT, speed for TTS).
    var language: String?
    var speed: Double?

    init(id: UUID = UUID(), kind: HistoryKind, text: String, modelID: String, voice: String? = nil,
         audioPath: String? = nil, createdAt: Date = Date(), duration: Double? = nil,
         language: String? = nil, speed: Double? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.modelID = modelID
        self.voice = voice
        self.audioPath = audioPath
        self.createdAt = createdAt
        self.duration = duration
        self.language = language
        self.speed = speed
    }

    var audioURL: URL? { audioPath.map { URL(fileURLWithPath: $0) } }

    var audioExists: Bool {
        guard let audioPath else { return false }
        return FileManager.default.fileExists(atPath: audioPath)
    }
}

/// Persists generated speech / transcriptions to `<appsupport>/history/history.json`.
@MainActor
final class HistoryStore: ObservableObject {
    /// Newest first.
    @Published private(set) var entries: [HistoryEntry] = []

    private let indexURL: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init(indexURL: URL = AppPaths.historyIndex) {
        self.indexURL = indexURL
        load()
    }

    var directory: URL { indexURL.deletingLastPathComponent() }

    func entries(of kind: HistoryKind) -> [HistoryEntry] {
        entries.filter { $0.kind == kind }
    }

    func entry(id: UUID) -> HistoryEntry? {
        entries.first { $0.id == id }
    }

    func add(_ entry: HistoryEntry) {
        entries.insert(entry, at: 0)
        save()
    }

    /// Convenience to record a TTS result.
    @discardableResult
    func addSpeech(text: String, modelID: String, voice: String?, speed: Double?, result: TTSResult) -> HistoryEntry {
        let entry = HistoryEntry(kind: .tts, text: text, modelID: modelID, voice: voice,
                                 audioPath: result.audioURL.path, duration: result.duration, speed: speed)
        add(entry)
        return entry
    }

    /// Convenience to record an STT result. If `audioURL` is outside the history dir it is copied in.
    @discardableResult
    func addTranscription(text: String, modelID: String, audioURL: URL?, result: TranscriptionResult) -> HistoryEntry {
        var storedPath: String?
        if let audioURL {
            if audioURL.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
                storedPath = audioURL.path
            } else {
                let ext = audioURL.pathExtension.isEmpty ? "wav" : audioURL.pathExtension
                let dest = directory.appendingPathComponent("\(UUID().uuidString).\(ext)")
                if (try? FileManager.default.copyItem(at: audioURL, to: dest)) != nil {
                    storedPath = dest.path
                }
            }
        }
        let entry = HistoryEntry(kind: .stt, text: text, modelID: modelID, audioPath: storedPath,
                                 duration: result.durationSeconds, language: result.language)
        add(entry)
        return entry
    }

    func update(_ entry: HistoryEntry) {
        guard let i = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[i] = entry
        save()
    }

    /// Deletes the entry and its audio file (only if the file lives inside the history directory).
    func delete(_ entry: HistoryEntry) {
        delete(ids: [entry.id])
    }

    func delete(ids: Set<UUID>) {
        let removed = entries.filter { ids.contains($0.id) }
        removed.forEach(removeAudio)
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    func clear(kind: HistoryKind? = nil) {
        let removed = kind.map { k in entries.filter { $0.kind == k } } ?? entries
        delete(ids: Set(removed.map(\.id)))
    }

    /// Total bytes of audio files referenced by history.
    var totalAudioBytes: Int64 {
        entries.reduce(0) { sum, e in
            guard let path = e.audioPath,
                  let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 else { return sum }
            return sum + size
        }
    }

    // MARK: - Persistence

    func load() {
        guard let data = try? Data(contentsOf: indexURL) else { entries = []; return }
        do {
            entries = try decoder.decode([HistoryEntry].self, from: data).sorted { $0.createdAt > $1.createdAt }
        } catch {
            // Keep a backup of an unreadable index rather than silently discarding it.
            let backup = indexURL.deletingPathExtension().appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: indexURL, to: backup)
            entries = []
        }
    }

    private func save() {
        AppPaths.ensureDirectory(directory)
        do {
            let data = try encoder.encode(entries)
            try data.write(to: indexURL, options: .atomic)
        } catch {
            NSLog("VoiceBox: failed to save history: \(error)")
        }
    }

    private func removeAudio(_ entry: HistoryEntry) {
        guard let url = entry.audioURL else { return }
        let inHistoryDir = url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
        if inHistoryDir { try? FileManager.default.removeItem(at: url) }
    }
}
