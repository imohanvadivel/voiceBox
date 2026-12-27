import Foundation

// MARK: - What the selected model can do

/// Language / translation options a speech-to-text model supports, derived from its model info.
struct TranscribeCapabilities: Equatable {
    /// Language codes offered besides auto-detect. Empty means the model takes no language choice.
    let languages: [String]
    /// The one language the model understands (e.g. "en" for `.en` Whisper checkpoints), if any.
    let fixedLanguage: String?
    /// Only multilingual Whisper models can translate to English.
    let canTranslate: Bool

    var canChooseLanguage: Bool { !languages.isEmpty }

    /// Offered languages as (code, name), sorted by name for the picker.
    var sortedLanguages: [(code: String, name: String)] {
        languages.map { (code: $0, name: TranscribeLanguage.name(for: $0) ?? $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func of(_ model: ModelInfo?) -> TranscribeCapabilities {
        // Nothing selected yet: offer everything so the options can be set up front.
        guard let model else {
            return .init(languages: TranscribeLanguage.whisperCodes, fixedLanguage: nil, canTranslate: true)
        }
        let id = model.id.lowercased()
        let declared = (model.languages ?? []).map { $0.lowercased() }.filter { !$0.isEmpty }
        let isWhisper = model.engine == "whisper" || (model.engine == nil && id.contains("whisper"))
        guard isWhisper else {
            // Other recognisers ignore language and translate settings.
            return .init(languages: [], fixedLanguage: declared.count == 1 ? declared[0] : nil, canTranslate: false)
        }
        if id.hasSuffix(".en") || declared == ["en"] {
            return .init(languages: [], fixedLanguage: "en", canTranslate: false)
        }
        let specific = declared.filter { $0 != "multilingual" }
        let languages = specific.count > 1 && !declared.contains("multilingual") ? specific : TranscribeLanguage.whisperCodes
        return .init(languages: languages, fixedLanguage: nil, canTranslate: true)
    }

    /// Options actually sent for a run: unsupported choices fall back to auto-detect / no translation.
    func options(language: String, timestamps: Bool, translate: Bool) -> TranscribeOptions {
        TranscribeOptions(language: languages.contains(language) ? language : "",
                          timestamps: timestamps,
                          translate: translate && canTranslate)
    }
}

// MARK: - Settings from the service

extension TranscribeOptions {
    /// The options a run sends to `model`: the shared choices as that model takes them (language,
    /// translate), timestamps from the model's own setting when it has one (else the built-in
    /// checkbox), and its non-default settings when the service described it (`capabilities`).
    @MainActor
    static func resolve(model: ModelInfo?, capabilities: ModelCapabilities?, language: String, translate: Bool,
                        legacyTimestamps: Bool, paramStore: ModelParamStore) -> TranscribeOptions {
        let timestamps: Bool
        if let param = capabilities?.parameter("timestamps"), let model {
            timestamps = TranscribeCapabilities.timestampsEnabled(paramStore.effectiveValue(param, modelID: model.id))
        } else {
            timestamps = capabilities == nil && legacyTimestamps // Described without timestamps: none.
        }
        var options = TranscribeCapabilities.of(model).options(language: language, timestamps: timestamps,
                                                               translate: translate)
        if let capabilities, let model {
            options.params = paramStore.requestParams(schema: capabilities.parameters, modelID: model.id)
        }
        return options
    }
}

extension TranscribeCapabilities {
    /// Whether a `timestamps` setting value asks for timed segments ("segment", "word", true).
    static func timestampsEnabled(_ value: ParamValue?) -> Bool {
        guard let value else { return false }
        if let flag = value.boolValue { return flag }
        let text = value.description.lowercased()
        return !["", "none", "off", "false", "0"].contains(text)
    }
}
