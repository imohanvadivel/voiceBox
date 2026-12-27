import Foundation
import SwiftUI

// MARK: - Capabilities cache

/// In-memory cache of `GET /models/{id}/capabilities`, keyed by model, voice and language.
/// Fetched only when the selected model or voice changes while the service is ready; never polled.
/// Shared by the Text to Speech and Speech to Text panels.
@MainActor
final class ModelCapabilitiesStore: ObservableObject {
    static let shared = ModelCapabilitiesStore()

    enum State: Equatable {
        case loading
        case loaded(ModelCapabilities)
        /// The service couldn't answer (e.g. an older service without this endpoint): panels fall
        /// back to their built-in controls and send no extra settings.
        case failed
    }

    @Published private(set) var states = BoundedCache<String, State>(capacity: 32)
    /// Key of the most recent successful fetch per model (parameters rarely depend on the voice,
    /// so they stay on screen while another voice's samples load).
    private var latestKeyByModel = BoundedCache<String, String>(capacity: 32)

    init() {}

    static func key(modelID: String, voice: String?, language: String?) -> String {
        "\(modelID)|\(voice ?? "")|\(language ?? "")"
    }

    func state(for key: String?) -> State? {
        guard let key else { return nil }
        return states[key]
    }

    /// Capabilities for exactly this model, voice and language, once loaded.
    func capabilities(for key: String?) -> ModelCapabilities? {
        if case .loaded(let caps)? = state(for: key) { return caps }
        return nil
    }

    /// The exact entry, else the latest loaded one of the same model.
    func parameterSource(for key: String?, modelID: String) -> ModelCapabilities? {
        if let exact = capabilities(for: key) { return exact }
        guard let latest = latestKeyByModel[modelID], case .loaded(let caps)? = states[latest] else { return nil }
        return caps
    }

    /// One fetch per key, owned by the store rather than by the view task that asked first. A
    /// requester that goes away (the model changed) doesn't cancel it, so switching A → B → A while
    /// A's fetch runs joins that fetch instead of finding a half-cancelled entry. The response is
    /// small and worth caching either way.
    private var fetches: [String: Task<Void, Never>] = [:]

    func load(modelID: String, voice: String?, language: String?, api: APIClient) async {
        await load(modelID: modelID, voice: voice, language: language) {
            try await api.getCapabilities(modelID: modelID, voice: voice, language: language)
        }
    }

    /// Waits for this key's capabilities: cached, the fetch already running, or a new one. Every
    /// fetch ends in `.loaded` or `.failed`, and a failed key is fetched again on the next request.
    func load(modelID: String, voice: String?, language: String?,
              fetch: @escaping @MainActor () async throws -> ModelCapabilities) async {
        let key = Self.key(modelID: modelID, voice: voice, language: language)
        if case .loaded? = states[key] { return }
        if let running = fetches[key] {
            await running.value
            return
        }
        states[key] = .loading
        let task = Task { [weak self] in
            let result: Result<ModelCapabilities, Error>
            do { result = .success(try await fetch()) } catch { result = .failure(error) }
            guard let self else { return }
            self.fetches[key] = nil
            switch result {
            case .success(let caps): self.store(caps, for: key, modelID: modelID)
            case .failure: self.states[key] = .failed
            }
        }
        fetches[key] = task
        await task.value
    }

    /// Records a fetched result (also used by checks).
    func store(_ caps: ModelCapabilities, for key: String, modelID: String) {
        states[key] = .loaded(caps)
        latestKeyByModel[modelID] = key
    }
}

// MARK: - Choosing values

/// Pure rules for turning stored values into what a request sends.
enum ParamResolver {
    /// The value converted to the parameter's type and clamped to its range, or nil when it
    /// can't be used (wrong type, unknown enum option, empty text).
    static func coerce(_ value: ParamValue?, for param: CapabilityParameter) -> ParamValue? {
        guard let value, let normalized = CapabilityParameter.normalize(value, as: param.type) else { return nil }
        switch param.type {
        case .float:
            guard let d = normalized.doubleValue else { return nil }
            return .double(clamp(d, param))
        case .int:
            guard let d = normalized.doubleValue else { return nil }
            return .int(Int(clamp(d.rounded(), param).rounded()))
        case .bool:
            return normalized
        case .enum:
            return param.options.first { matches($0.value, normalized) }?.value
        case .string:
            guard let text = normalized.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return .string(text)
        }
    }

    /// What the model will use: the stored value when valid, else the default (nil = engine default).
    static func effective(_ stored: ParamValue?, for param: CapabilityParameter) -> ParamValue? {
        coerce(stored, for: param) ?? param.defaultValue
    }

    static func isDefault(_ value: ParamValue?, for param: CapabilityParameter) -> Bool {
        guard let value = coerce(value, for: param) else { return true }
        guard let def = param.defaultValue else { return false }
        return matches(value, def)
    }

    /// Settings to send: only valid, non-default values of parameters in `schema`, minus ids the
    /// request already carries as top-level fields (e.g. `speed`).
    static func requestParams(schema: [CapabilityParameter], stored: [String: ParamValue],
                              excluding: Set<String> = []) -> [String: ParamValue] {
        var out: [String: ParamValue] = [:]
        for param in schema where !excluding.contains(param.id) {
            guard let value = coerce(stored[param.id], for: param), !isDefault(value, for: param) else { continue }
            out[param.id] = value
        }
        return out
    }

    static func matches(_ a: ParamValue, _ b: ParamValue) -> Bool {
        if a == b { return true }
        if let x = a.doubleValue, let y = b.doubleValue, a.boolValue == nil, b.boolValue == nil {
            return abs(x - y) < 1e-9
        }
        return a.description == b.description
    }

    private static func clamp(_ value: Double, _ param: CapabilityParameter) -> Double {
        var v = value
        if let min = param.min { v = Swift.max(v, min) }
        if let max = param.max { v = Swift.min(v, max) }
        return v
    }

    // MARK: Display

    /// "0.67", "42", "On", "Segments", "Not set".
    static func display(_ value: ParamValue?, for param: CapabilityParameter) -> String {
        guard let value else { return param.nullable ? "Automatic" : "Default" }
        switch param.type {
        case .float:
            return number(value.doubleValue ?? 0, step: param.step) + (param.unit.map { $0 == "×" ? $0 : " \($0)" } ?? "")
        case .int:
            return value.description + (param.unit.map { " \($0)" } ?? "")
        case .bool:
            return value.boolValue == true ? "On" : "Off"
        case .enum:
            return param.options.first { matches($0.value, value) }?.label ?? value.description
        case .string:
            return value.stringValue ?? value.description
        }
    }

    /// Fixed decimals from the step (0.05 → 2), trailing zeros trimmed.
    static func number(_ value: Double, step: Double?) -> String {
        let decimals: Int
        if let step, step > 0, step < 1 {
            decimals = min(Int((-log10(step)).rounded(.up)), 4)
        } else if step != nil {
            decimals = 0
        } else {
            decimals = 2
        }
        var text = String(format: "%.\(decimals)f", value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    /// Numbers with a huge or open range (seeds, token counts) get a text field instead of a slider or menu.
    static func usesTextField(_ param: CapabilityParameter) -> Bool {
        guard param.type == .int || param.type == .float else { return false }
        guard let min = param.min, let max = param.max, max > min else { return true }
        if param.nullable && param.defaultValue == nil { return true }
        let step = param.step ?? (param.type == .int ? 1 : (max - min) / 100)
        return param.type == .int && (max - min) / Swift.max(step, 1e-9) > 200
    }

    /// Menu choices for a bounded number in the compact strip: every step when there are few,
    /// otherwise seven evenly spaced values, always including the default and `current`.
    static func presets(for param: CapabilityParameter, including current: Double?) -> [Double] {
        guard let min = param.min, let max = param.max, max > min else { return [] }
        let step = param.step ?? (param.type == .int ? 1 : 0)
        var values: [Double] = []
        if step > 0, (max - min) / step <= 12 {
            var v = min
            while v <= max + step / 2 { values.append(v); v += step }
        } else {
            for i in 0...6 {
                var v = min + (max - min) * Double(i) / 6
                if step > 0 { v = (v / step).rounded() * step }
                values.append(v)
            }
        }
        if let def = param.defaultValue?.doubleValue { values.append(def) }
        if let current { values.append(current) }
        let rounded = values.map { ($0 * 10_000).rounded() / 10_000 }.filter { $0 >= min - 1e-9 && $0 <= max + 1e-9 }
        return Array(Set(rounded)).sorted()
    }
}

// MARK: - Remembered values

/// Per-model setting values, remembered in UserDefaults. Only non-default values are stored, so a
/// new default from the service applies automatically.
@MainActor
final class ModelParamStore: ObservableObject {
    static let shared = ModelParamStore()
    static let keyPrefix = "modelParams."

    private let defaults: UserDefaults
    /// Decoded values per model; not @Published (reads fill it lazily), changes announce themselves.
    private var cache = BoundedCache<String, [String: ParamValue]>(capacity: 32)
    /// Models with a changed setting that needs a reload, changed while the model was in memory.
    @Published private(set) var pendingReload: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func values(for modelID: String) -> [String: ParamValue] {
        if let cached = cache[modelID] { return cached }
        var decoded: [String: ParamValue] = [:]
        if let data = defaults.data(forKey: Self.keyPrefix + modelID),
           let values = try? JSONDecoder().decode([String: ParamValue].self, from: data) {
            decoded = values
        }
        cache[modelID] = decoded
        return decoded
    }

    func storedValue(_ param: CapabilityParameter, modelID: String) -> ParamValue? {
        ParamResolver.coerce(values(for: modelID)[param.id], for: param)
    }

    func effectiveValue(_ param: CapabilityParameter, modelID: String) -> ParamValue? {
        ParamResolver.effective(values(for: modelID)[param.id], for: param)
    }

    /// Sets a value (clamped); nil or the default forgets it. `modelLoaded` marks a reload as
    /// pending when the parameter only applies at load time.
    func set(_ value: ParamValue?, for param: CapabilityParameter, modelID: String, modelLoaded: Bool = false) {
        var values = values(for: modelID)
        let old = ParamResolver.effective(values[param.id], for: param)
        let coerced = ParamResolver.coerce(value, for: param)
        if let coerced, !ParamResolver.isDefault(coerced, for: param) {
            values[param.id] = coerced
        } else {
            values.removeValue(forKey: param.id)
        }
        let new = ParamResolver.effective(values[param.id], for: param)
        guard values != self.values(for: modelID) else { return }
        objectWillChange.send()
        save(values, modelID: modelID)
        if param.requiresReload, modelLoaded, old != new { pendingReload.insert(modelID) }
    }

    /// Forgets the values of `params` (the Options popover's Reset to Defaults).
    func reset(_ params: [CapabilityParameter], modelID: String, modelLoaded: Bool = false) {
        var values = values(for: modelID)
        let ids = Set(params.map(\.id))
        let reloads = params.contains { $0.requiresReload && values[$0.id] != nil }
        values = values.filter { !ids.contains($0.key) }
        guard values != self.values(for: modelID) else { return }
        objectWillChange.send()
        save(values, modelID: modelID)
        if reloads, modelLoaded { pendingReload.insert(modelID) }
    }

    func hasNonDefault(_ params: [CapabilityParameter], modelID: String) -> Bool {
        let values = values(for: modelID)
        return params.contains { !ParamResolver.isDefault(values[$0.id], for: $0) }
    }

    func requestParams(schema: [CapabilityParameter], modelID: String, excluding: Set<String> = []) -> [String: ParamValue] {
        ParamResolver.requestParams(schema: schema, stored: values(for: modelID), excluding: excluding)
    }

    func clearPendingReload(_ modelID: String) {
        pendingReload.remove(modelID)
    }

    private func save(_ values: [String: ParamValue], modelID: String) {
        cache[modelID] = values
        let key = Self.keyPrefix + modelID
        if values.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(values) {
            defaults.set(data, forKey: key)
        }
    }
}
