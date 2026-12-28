import Foundation

/// Async HTTP client for the local VoiceBox backend. Thread-safe; the base URL is updated by
/// `BackendManager` whenever the backend (re)starts on a port.
final class APIClient: @unchecked Sendable {
    private let lock = NSLock()
    private var _baseURL: URL?
    private let session: URLSession

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()

    init(baseURL: URL? = nil) {
        _baseURL = baseURL
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600     // model loading / long generations
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    var baseURL: URL? {
        get { lock.lock(); defer { lock.unlock() }; return _baseURL }
        set { lock.lock(); _baseURL = newValue; lock.unlock() }
    }

    // MARK: - Endpoints

    func health(timeout: TimeInterval = 5) async throws -> HealthInfo {
        try await get("health", timeout: timeout)
    }

    func installedModels() async throws -> [ModelInfo] {
        let r: ModelsResponse = try await get("models/installed")
        return r.models
    }

    func curatedModels() async throws -> [ModelInfo] {
        let r: ModelsResponse = try await get("models/curated")
        return r.models
    }

    func catalog(task: ModelTask,
                 search: String? = nil,
                 limit: Int = 50,
                 supportedOnly: Bool = false,
                 sort: String = "downloads",
                 cursor: String? = nil) async throws -> CatalogResult {
        var query = [
            URLQueryItem(name: "task", value: task.rawValue),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "supported_only", value: supportedOnly ? "true" : "false"),
            URLQueryItem(name: "sort", value: sort),
        ]
        if let search, !search.trimmingCharacters(in: .whitespaces).isEmpty {
            query.append(URLQueryItem(name: "search", value: search))
        }
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let r: ModelsResponse = try await get("models/catalog", query: query, timeout: 30)
        return CatalogResult(models: r.models, offline: r.offline ?? false, nextCursor: r.nextCursor, notice: r.notice)
    }

    func voices(modelID: String) async throws -> VoicesResponse {
        try await get("models/\(modelID)/voices")
    }

    /// Settings, input markup, samples and tips for a model, resolved for a voice and language.
    func getCapabilities(modelID: String, voice: String? = nil, language: String? = nil) async throws -> ModelCapabilities {
        var query: [URLQueryItem] = []
        if let voice, !voice.isEmpty { query.append(URLQueryItem(name: "voice", value: voice)) }
        if let language, !language.isEmpty { query.append(URLQueryItem(name: "language", value: language)) }
        return try await get("models/\(modelID)/capabilities", query: query, timeout: 20)
    }

    func startDownload(modelID: String) async throws -> DownloadJob {
        let r: DownloadJobResponse = try await send("models/download", method: "POST", json: ["model_id": modelID])
        return r.job
    }

    func downloads() async throws -> [DownloadJob] {
        let r: DownloadJobsResponse = try await get("downloads", timeout: 10)
        return r.jobs
    }

    func download(jobID: String) async throws -> DownloadJob {
        let r: DownloadJobResponse = try await get("downloads/\(jobID)")
        return r.job
    }

    func cancelDownload(jobID: String) async throws -> DownloadJob {
        let r: DownloadJobResponse = try await send("downloads/\(jobID)", method: "DELETE")
        return r.job
    }

    @discardableResult
    func deleteModel(modelID: String) async throws -> DeleteModelResponse {
        try await send("models/\(modelID)", method: "DELETE")
    }

    func storage() async throws -> StorageInfo {
        try await get("storage")
    }

    /// Loads a downloaded model into memory (may take a while on first use).
    @discardableResult
    func load(modelID: String) async throws -> LoadModelResponse {
        try await send("models/\(modelID)/load", method: "POST")
    }

    /// Model ids currently held in memory by the service.
    func loadedModels() async throws -> [String] {
        let r: LoadedModelsResponse = try await get("models/loaded", timeout: 10)
        return r.models
    }

    @discardableResult
    func unload(modelID: String) async throws -> Bool {
        let r: UnloadResponse = try await send("models/\(modelID)/unload", method: "POST")
        return r.unloaded
    }

    func shutdown() async {
        _ = try? await rawRequest(path: "shutdown", method: "POST", timeout: 2)
    }

    /// Synthesizes speech and writes the WAV into the history directory (or `destination`).
    func synthesize(modelID: String,
                    text: String,
                    voice: String? = nil,
                    speed: Double = 1.0,
                    language: String? = nil,
                    params: [String: ParamValue]? = nil,
                    destination: URL? = nil) async throws -> TTSResult {
        struct Body: Encodable {
            let modelId: String
            let text: String
            let voice: String?
            let speed: Double
            let language: String?
            /// Extra model settings; omitted when empty so older services keep working.
            let params: [String: ParamValue]?

            private enum CodingKeys: String, CodingKey {
                case modelId = "model_id", text, voice, speed, language, params
            }
        }
        // A plain encoder: the snake-case strategy would also rewrite the keys inside `params`.
        let body = try JSONEncoder().encode(Body(modelId: modelID, text: text, voice: voice, speed: speed,
                                                 language: language,
                                                 params: params?.isEmpty == false ? params : nil))
        let (data, response) = try await rawRequest(path: "tts", method: "POST", body: body,
                                                    contentType: "application/json")
        let url = destination ?? AppPaths.history.appendingPathComponent("\(UUID().uuidString).wav")
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw APIError.transport("Couldn't save audio: \(error.localizedDescription)")
        }
        let sampleRate = Int(response.value(forHTTPHeaderField: "X-Sample-Rate") ?? "") ?? 24_000
        var duration = Double(response.value(forHTTPHeaderField: "X-Duration-Seconds") ?? "") ?? 0
        if duration <= 0 {
            // 16-bit mono PCM: approximate from payload size minus 44-byte header.
            duration = Double(max(data.count - 44, 0)) / Double(sampleRate * 2)
        }
        let generation = Double(response.value(forHTTPHeaderField: "X-Generation-Seconds") ?? "") ?? 0
        return TTSResult(audioURL: url, sampleRate: sampleRate, duration: duration, generationSeconds: generation)
    }

    func transcribe(fileURL: URL,
                    modelID: String,
                    language: String? = nil,
                    timestamps: Bool = false,
                    task: TranscriptionTask = .transcribe,
                    params: [String: ParamValue]? = nil) async throws -> TranscriptionResult {
        let boundary = "VoiceBox-\(UUID().uuidString)"
        var head = Data()
        func field(_ name: String, _ value: String) {
            head.append("--\(boundary)\r\n".data(using: .utf8)!)
            head.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            head.append("\(value)\r\n".data(using: .utf8)!)
        }
        field("model_id", modelID)
        if let language, !language.isEmpty { field("language", language) }
        field("timestamps", timestamps ? "true" : "false")
        field("task", task.rawValue)
        if let params, !params.isEmpty {
            // A JSON object in one form field; plain encoder so setting ids stay verbatim.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let json = try? encoder.encode(params), let string = String(data: json, encoding: .utf8) {
                field("params", string)
            }
        }
        let filename = fileURL.lastPathComponent.replacingOccurrences(of: "\"", with: "")
        head.append("--\(boundary)\r\n".data(using: .utf8)!)
        head.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        head.append("Content-Type: \(Self.mimeType(for: fileURL))\r\n\r\n".data(using: .utf8)!)
        let tail = "\r\n--\(boundary)--\r\n".data(using: .utf8)!

        // Stream the audio through a temporary multipart file instead of holding it in memory.
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceBox-upload-\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        do {
            try Self.writeMultipart(to: bodyURL, head: head, file: fileURL, tail: tail)
        } catch {
            throw APIError.transport("Couldn't read audio file: \(error.localizedDescription)")
        }

        let (data, _) = try await rawRequest(path: "stt", method: "POST", uploadFile: bodyURL,
                                             contentType: "multipart/form-data; boundary=\(boundary)")
        return try decode(TranscriptionResult.self, from: data)
    }

    /// Writes `head`, the contents of `file` (copied in 1 MB chunks) and `tail` to `url`.
    private static func writeMultipart(to url: URL, head: Data, file: URL, tail: Data) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        try output.write(contentsOf: head)
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try output.write(contentsOf: tail)
    }

    // MARK: - Plumbing

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [], timeout: TimeInterval? = nil) async throws -> T {
        let (data, _) = try await rawRequest(path: path, method: "GET", query: query, timeout: timeout)
        return try decode(T.self, from: data)
    }

    private func send<T: Decodable>(_ path: String, method: String, json: [String: String]? = nil) async throws -> T {
        var body: Data?
        if let json { body = try JSONSerialization.data(withJSONObject: json) }
        let (data, _) = try await rawRequest(path: path, method: method, body: body,
                                             contentType: body == nil ? nil : "application/json")
        return try decode(T.self, from: data)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try decoder.decode(T.self, from: data) } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    /// Builds a URL keeping "/" inside model ids verbatim (not percent-encoded).
    private func makeURL(path: String, query: [URLQueryItem]) throws -> URL {
        guard let base = baseURL else { throw APIError.backendUnavailable }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw APIError.invalidResponse
        }
        components.percentEncodedPath = "/" + encodedPath
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw APIError.invalidResponse }
        return url
    }

    @discardableResult
    private func rawRequest(path: String,
                            method: String,
                            query: [URLQueryItem] = [],
                            body: Data? = nil,
                            uploadFile: URL? = nil,
                            contentType: String? = nil,
                            timeout: TimeInterval? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try makeURL(path: path, query: query))
        request.httpMethod = method
        if uploadFile == nil { request.httpBody = body }
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let timeout { request.timeoutInterval = timeout }

        let data: Data
        let response: URLResponse
        do {
            if let uploadFile {
                (data, response) = try await session.upload(for: request, fromFile: uploadFile)
            } else {
                (data, response) = try await session.data(for: request)
            }
        } catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
            throw APIError.backendUnavailable
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw APIError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let detail = (try? decoder.decode(APIErrorBody.self, from: data))?.detail
                ?? String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw APIError.server(status: http.statusCode, message: detail)
        }
        return (data, http)
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "wav": return "audio/wav"
        case "mp3": return "audio/mpeg"
        case "m4a", "mp4", "aac": return "audio/mp4"
        case "flac": return "audio/flac"
        case "ogg", "oga": return "audio/ogg"
        default: return "application/octet-stream"
        }
    }
}
