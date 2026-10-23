import Foundation

// MARK: - Model metadata

enum ModelTask: String, Codable, CaseIterable, Identifiable, Sendable {
    case tts
    case stt

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .tts: return "Text to Speech"
        case .stt: return "Speech to Text"
        }
    }

    var shortName: String {
        switch self {
        case .tts: return "TTS"
        case .stt: return "STT"
        }
    }
}

struct ModelInfo: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var task: ModelTask
    var engine: String?
    var supported: Bool
    var unsupportedReason: String?
    var installed: Bool
    var sizeBytes: Int64?
    var description: String?
    var languages: [String]?
    var downloads: Int?
    var likes: Int?
    var curated: Bool?
    var recommended: Bool?
    var hasVoices: Bool?

    var isCurated: Bool { curated ?? false }
    var isRecommended: Bool { recommended ?? false }
    var supportsVoices: Bool { hasVoices ?? false }
    /// Repository owner, e.g. "hexgrad" for "hexgrad/Kokoro-82M".
    var author: String? {
        let parts = id.split(separator: "/", maxSplits: 1)
        return parts.count == 2 ? String(parts[0]) : nil
    }
    var huggingFaceURL: URL? { URL(string: "https://huggingface.co/\(id)") }
}

struct ModelsResponse: Codable, Sendable {
    let models: [ModelInfo]
    var offline: Bool?

    private enum CodingKeys: String, CodingKey { case models, offline }

    /// Decodes rows one by one and drops any the app can't represent (e.g. a stray cache repo the
    /// backend reports with `"task": null`), so one odd entry doesn't fail the whole list.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        offline = try container.decodeIfPresent(Bool.self, forKey: .offline)
        var rows = try container.nestedUnkeyedContainer(forKey: .models)
        var decoded: [ModelInfo] = []
        while !rows.isAtEnd {
            if let model = try? rows.decode(ModelInfo.self) {
                decoded.append(model)
            } else {
                _ = try? rows.decode(DiscardedValue.self)
            }
        }
        models = decoded
    }

    init(models: [ModelInfo], offline: Bool? = nil) {
        self.models = models
        self.offline = offline
    }

    /// Consumes one array element of any shape.
    private struct DiscardedValue: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

/// Result of a catalog search; `offline` is true when the Hub could not be reached.
struct CatalogResult: Sendable {
    let models: [ModelInfo]
    let offline: Bool
}

// MARK: - Voices

struct VoiceInfo: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var language: String?
    var gender: String?
}

struct VoicesResponse: Codable, Sendable {
    let voices: [VoiceInfo]
    var `default`: String?
}

// MARK: - Downloads

enum DownloadStatus: String, Codable, Sendable {
    case queued, downloading, completed, failed, cancelled

    var isActive: Bool { self == .queued || self == .downloading }
}

struct DownloadJob: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var modelId: String
    var status: DownloadStatus
    var downloadedBytes: Int64?
    var totalBytes: Int64?
    var progress: Double?
    var error: String?

    var isActive: Bool { status.isActive }
    var fractionCompleted: Double { min(max(progress ?? 0, 0), 1) }
}

struct DownloadJobResponse: Codable, Sendable { let job: DownloadJob }
struct DownloadJobsResponse: Codable, Sendable { let jobs: [DownloadJob] }

// MARK: - Storage

struct StorageModelUsage: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var sizeBytes: Int64
}

struct StorageInfo: Codable, Sendable {
    var totalBytes: Int64
    var cacheDir: String?
    var models: [StorageModelUsage]
    var diskFreeBytes: Int64?
}

struct DeleteModelResponse: Codable, Sendable {
    var deleted: Bool
    var freedBytes: Int64?
}

struct UnloadResponse: Codable, Sendable { var unloaded: Bool }

// MARK: - Health

struct HealthInfo: Codable, Sendable {
    var status: String
    var version: String?
    var device: String?
    var python: String?
    var torch: String?
}

// MARK: - Transcription

struct Segment: Codable, Hashable, Identifiable, Sendable {
    var start: Double
    var end: Double
    var text: String

    var id: String { "\(start)-\(end)-\(text.hashValue)" }
}

struct TranscriptionResult: Codable, Sendable {
    var text: String
    var language: String?
    var durationSeconds: Double?
    var generationSeconds: Double?
    var segments: [Segment]?
}

enum TranscriptionTask: String, Codable, Sendable {
    case transcribe, translate
}

// MARK: - TTS

struct TTSResult: Sendable, Hashable {
    /// Location of the generated WAV file (inside the history directory).
    let audioURL: URL
    let sampleRate: Int
    let duration: Double
    let generationSeconds: Double
}

// MARK: - Errors

struct APIErrorBody: Codable { let detail: String? }

enum APIError: LocalizedError, Sendable {
    case backendUnavailable
    case invalidResponse
    case server(status: Int, message: String)
    case decoding(String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .backendUnavailable: return "The VoiceBox engine isn't running."
        case .invalidResponse: return "Received an invalid response from the engine."
        case .server(_, let message): return message
        case .decoding(let message): return "Couldn't read the engine's response: \(message)"
        case .transport(let message): return message
        }
    }
}
