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
    /// Catalog only: cursor of the next page, nil when the listing is exhausted.
    var nextCursor: String?

    var notice: String?

    private enum CodingKeys: String, CodingKey { case models, offline, nextCursor, notice }

    /// Decodes rows one by one and drops any the app can't represent (e.g. a stray cache repo the
    /// backend reports with `"task": null`), so one odd entry doesn't fail the whole list.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        offline = try container.decodeIfPresent(Bool.self, forKey: .offline)
        notice = try container.decodeIfPresent(String.self, forKey: .notice)
        nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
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

/// One page of a catalog search; `offline` is true when the Hub could not be reached.
struct CatalogResult: Sendable {
    let models: [ModelInfo]
    let offline: Bool
    /// Pass back as `cursor` to fetch the next page; nil when there are no more results.
    var nextCursor: String? = nil
    var notice: String?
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

/// `POST /models/{id}/load`
struct LoadModelResponse: Codable, Sendable {
    var loaded: Bool
    var modelId: String?
    var loadSeconds: Double?
}

/// `GET /models/loaded` — ids of models held in memory, least- to most-recently used.
struct LoadedModelsResponse: Codable, Sendable { var models: [String] }

// MARK: - Health

struct HealthInfo: Codable, Sendable {
    var status: String
    var version: String?
    var device: String?
    var python: String?
    var torch: String?
    var instanceId: String?
    var background: Bool?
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
        case .backendUnavailable: return "The VoiceBox service isn't running."
        case .invalidResponse: return "Received an invalid response from the service."
        case .server(_, let message): return message
        case .decoding(let message): return "Couldn't read the service's response: \(message)"
        case .transport(let message): return message
        }
    }
}

// MARK: - Model capabilities

/// A JSON scalar used for model settings (`params` on /tts and /stt, and their defaults).
enum ParamValue: Codable, Hashable, Sendable, CustomStringConvertible {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        case .string(let value): return Double(value.trimmingCharacters(in: .whitespaces))
        case .bool: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .string(let value):
            switch value.lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        default: return nil
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var description: String {
        switch self {
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .string(let value): return value
        }
    }
}

/// One setting a model's engine accepts (`GET /models/{id}/capabilities`, `parameters[]`).
struct CapabilityParameter: Decodable, Identifiable, Hashable, Sendable {
    enum Kind: String, Decodable, Sendable { case float, int, bool, `enum`, string }
    /// `basic` settings sit inline in the control strip; `advanced` ones in the Options popover.
    enum Group: String, Sendable { case basic, advanced }

    struct Option: Decodable, Hashable, Sendable {
        let value: ParamValue
        let label: String
    }

    let id: String
    var label: String
    var type: Kind
    var min: Double?
    var max: Double?
    var step: Double?
    /// Normalized to `type` (a float default of `1` decodes as `.double(1)`); nil when null or absent.
    var defaultValue: ParamValue?
    var options: [Option]
    var group: Group
    var help: String?
    var unit: String?
    var nullable: Bool
    var requiresReload: Bool

    private enum CodingKeys: String, CodingKey {
        case id, label, type, min, max, step, options, group, help, unit, nullable, requiresReload
        case defaultValue = "default"
    }

    init(id: String, label: String, type: Kind, min: Double? = nil, max: Double? = nil, step: Double? = nil,
         defaultValue: ParamValue? = nil, options: [Option] = [], group: Group = .advanced, help: String? = nil,
         unit: String? = nil, nullable: Bool = false, requiresReload: Bool = false) {
        self.id = id
        self.label = label
        self.type = type
        self.min = min
        self.max = max
        self.step = step
        self.defaultValue = defaultValue.flatMap { Self.normalize($0, as: type) }
        self.options = options
        self.group = group
        self.help = help
        self.unit = unit
        self.nullable = nullable
        self.requiresReload = requiresReload
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let kind = try c.decode(Kind.self, forKey: .type)
        type = kind
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
        min = try c.decodeIfPresent(Double.self, forKey: .min)
        max = try c.decodeIfPresent(Double.self, forKey: .max)
        step = try c.decodeIfPresent(Double.self, forKey: .step)
        let rawDefault = try c.decodeIfPresent(ParamValue.self, forKey: .defaultValue)
        defaultValue = rawDefault.flatMap { Self.normalize($0, as: kind) }
        options = try c.decodeIfPresent([Option].self, forKey: .options) ?? []
        // Unknown groups are kept out of the crowded control strip.
        group = (try c.decodeIfPresent(String.self, forKey: .group)).flatMap(Group.init(rawValue:)) ?? .advanced
        help = try c.decodeIfPresent(String.self, forKey: .help)
        unit = try c.decodeIfPresent(String.self, forKey: .unit)
        nullable = try c.decodeIfPresent(Bool.self, forKey: .nullable) ?? false
        requiresReload = try c.decodeIfPresent(Bool.self, forKey: .requiresReload) ?? false
    }

    /// Converts a JSON scalar to the parameter's type, or nil when it can't represent one.
    static func normalize(_ value: ParamValue, as type: Kind) -> ParamValue? {
        switch type {
        case .float:
            return value.doubleValue.flatMap { $0.isFinite ? .double($0) : nil }
        case .int:
            guard let d = value.doubleValue, d.isFinite, abs(d) < 9e15 else { return nil }
            return .int(Int(d.rounded()))
        case .bool:
            return value.boolValue.map(ParamValue.bool)
        case .enum:
            return value
        case .string:
            if case .string = value { return value }
            return .string(value.description)
        }
    }
}

/// `GET /models/{id}/capabilities`: settings and samples for one model, resolved for the
/// selected voice and language.
struct ModelCapabilities: Decodable, Hashable, Sendable {
    struct Sample: Decodable, Identifiable, Hashable, Sendable {
        let id: String
        var title: String
        var symbol: String?
        var text: String
    }

    let modelId: String
    var engine: String?
    var task: String?
    var parameters: [CapabilityParameter]
    var samples: [Sample]

    private enum CodingKeys: String, CodingKey {
        case modelId, engine, task, parameters, samples
    }

    init(modelId: String, engine: String? = nil, task: String? = nil, parameters: [CapabilityParameter] = [],
         samples: [Sample] = []) {
        self.modelId = modelId
        self.engine = engine
        self.task = task
        self.parameters = parameters
        self.samples = samples
    }

    /// Lenient: a parameter or sample of a kind this build doesn't know is dropped, not fatal.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelId = try c.decode(String.self, forKey: .modelId)
        engine = try c.decodeIfPresent(String.self, forKey: .engine)
        task = try c.decodeIfPresent(String.self, forKey: .task)
        parameters = try c.decodeIfPresent(LossyArray<CapabilityParameter>.self, forKey: .parameters)?.elements ?? []
        samples = (try c.decodeIfPresent(LossyArray<Sample>.self, forKey: .samples)?.elements ?? [])
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var basicParameters: [CapabilityParameter] { parameters.filter { $0.group == .basic } }
    var advancedParameters: [CapabilityParameter] { parameters.filter { $0.group == .advanced } }
    func parameter(_ id: String) -> CapabilityParameter? { parameters.first { $0.id == id } }
}

/// Decodes an array element by element, skipping elements that fail to decode.
private struct LossyArray<Element: Decodable>: Decodable {
    let elements: [Element]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var out: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                out.append(element)
            } else {
                _ = try? container.decode(Skip.self)
            }
        }
        elements = out
    }

    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }
}
