import Foundation
import SwiftUI

// MARK: - Filesystem locations

/// Well-known on-disk locations used by the app and the backend (see CONTRACT.md, "Runtime paths").
enum AppPaths {
    static let appSupport: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("VoiceBox", isDirectory: true)
        ensureDirectory(dir)
        return dir
    }()

    static var venv: URL { appSupport.appendingPathComponent("venv", isDirectory: true) }
    static var python: URL { venv.appendingPathComponent("bin/python") }
    static var hfCache: URL { appSupport.appendingPathComponent("hf-cache", isDirectory: true) }
    static var history: URL {
        let dir = appSupport.appendingPathComponent("history", isDirectory: true)
        ensureDirectory(dir)
        return dir
    }
    static var historyIndex: URL { history.appendingPathComponent("history.json") }
    static var backendLog: URL { appSupport.appendingPathComponent("backend.log") }

    static func ensureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

// MARK: - User settings

/// UserDefaults keys. Use with `@AppStorage(SettingsKey.defaultSpeed)` in views, or via `AppSettings`.
enum SettingsKey {
    static let selectedTTSModel = "selectedTTSModel"
    static let selectedSTTModel = "selectedSTTModel"
    static let selectedVoicePrefix = "selectedVoice."   // + model id
    static let defaultSpeed = "defaultSpeed"
    static let autoplay = "autoplay"
    static let launchBackendOnStart = "launchBackendOnStart"
    static let hfToken = "hfToken"
    static let sttLanguage = "sttLanguage"
    static let sttTimestamps = "sttTimestamps"
    static let saveToHistory = "saveToHistory"
}

/// Typed, UserDefaults-backed settings. Static accessors so any layer can read them.
enum AppSettings {
    static let defaultTTSModel = "hexgrad/Kokoro-82M"
    static let defaultSTTModel = "openai/whisper-small"

    private static var defaults: UserDefaults { .standard }

    static func registerDefaults() {
        defaults.register(defaults: [
            SettingsKey.selectedTTSModel: defaultTTSModel,
            SettingsKey.selectedSTTModel: defaultSTTModel,
            SettingsKey.defaultSpeed: 1.0,
            SettingsKey.autoplay: true,
            SettingsKey.launchBackendOnStart: true,
            SettingsKey.sttTimestamps: false,
            SettingsKey.saveToHistory: true,
        ])
    }

    static var selectedTTSModel: String {
        get { defaults.string(forKey: SettingsKey.selectedTTSModel) ?? defaultTTSModel }
        set { defaults.set(newValue, forKey: SettingsKey.selectedTTSModel) }
    }

    static var selectedSTTModel: String {
        get { defaults.string(forKey: SettingsKey.selectedSTTModel) ?? defaultSTTModel }
        set { defaults.set(newValue, forKey: SettingsKey.selectedSTTModel) }
    }

    static var defaultSpeed: Double {
        get { let v = defaults.double(forKey: SettingsKey.defaultSpeed); return v > 0 ? v : 1.0 }
        set { defaults.set(newValue, forKey: SettingsKey.defaultSpeed) }
    }

    static var autoplay: Bool {
        get { defaults.bool(forKey: SettingsKey.autoplay) }
        set { defaults.set(newValue, forKey: SettingsKey.autoplay) }
    }

    static var launchBackendOnStart: Bool {
        get { defaults.bool(forKey: SettingsKey.launchBackendOnStart) }
        set { defaults.set(newValue, forKey: SettingsKey.launchBackendOnStart) }
    }

    static var saveToHistory: Bool {
        get { defaults.bool(forKey: SettingsKey.saveToHistory) }
        set { defaults.set(newValue, forKey: SettingsKey.saveToHistory) }
    }

    /// Optional Hugging Face token (for gated models / higher rate limits). Empty → nil.
    static var hfToken: String? {
        get {
            let token = defaults.string(forKey: SettingsKey.hfToken)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (token?.isEmpty ?? true) ? nil : token
        }
        set { defaults.set(newValue, forKey: SettingsKey.hfToken) }
    }

    static func selectedVoice(for modelID: String) -> String? {
        defaults.string(forKey: SettingsKey.selectedVoicePrefix + modelID)
    }

    static func setSelectedVoice(_ voice: String?, for modelID: String) {
        defaults.set(voice, forKey: SettingsKey.selectedVoicePrefix + modelID)
    }
}
