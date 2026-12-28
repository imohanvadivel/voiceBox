import Foundation
import SwiftUI

// MARK: - Filesystem locations

/// Well-known on-disk locations used by the app and the backend (see CONTRACT.md, "Runtime paths").
enum AppPaths {
    static let appSupport: URL = {
        if let path = ProcessInfo.processInfo.environment["VOICEBOX_APP_SUPPORT"], !path.isEmpty {
            let directory = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            ensureDirectory(directory)
            return directory
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("VoiceBox", isDirectory: true)
        ensureDirectory(dir)
        return dir
    }()

    static var venv: URL { appSupport.appendingPathComponent("venv", isDirectory: true) }
    static var incompleteSetup: URL { appSupport.appendingPathComponent(".setup-incomplete") }
    static var python: URL { venv.appendingPathComponent("bin/python") }
    static var hfCache: URL { appSupport.appendingPathComponent("hf-cache", isDirectory: true) }
    static var history: URL {
        let dir = appSupport.appendingPathComponent("history", isDirectory: true)
        ensureDirectory(dir)
        return dir
    }
    static var historyIndex: URL { history.appendingPathComponent("history.json") }
    static var backendLog: URL { appSupport.appendingPathComponent("backend.log") }
    /// Python's bytecode cache (`PYTHONPYCACHEPREFIX`). Kept out of the backend sources, which live
    /// inside the signed app bundle: writing `__pycache__` there would break its code signature.
    static var pycache: URL { appSupport.appendingPathComponent("pycache", isDirectory: true) }
    static var serviceRuntime: URL { appSupport.appendingPathComponent("service.json") }
    static var serviceSettings: URL { appSupport.appendingPathComponent("service-settings.json") }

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
    /// Speed for models without their own (`speedPrefix` + model id), set in Settings.
    static let defaultSpeed = "defaultSpeed"
    static let speedPrefix = "speed."   // + model id
    static let autoplay = "autoplay"
    static let launchBackendOnStart = "launchBackendOnStart"
    static let hfToken = "hfToken"
    static let sttLanguage = "sttLanguage"
    static let sttTimestamps = "sttTimestamps"
    static let saveToHistory = "saveToHistory"
    /// The starter-models screen was finished or skipped (or wasn't needed).
    static let starterModelsSeen = "onboarding.starterModelsSeen"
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

    /// Always true: every take is kept in the history pane until the user deletes it, so it can be
    /// replayed and exported after relaunch. Kept as a property for source compatibility.
    static var saveToHistory: Bool {
        get { true }
        set { _ = newValue }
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

    /// Speed picked for one model in the Text to Speech strip; nil = use `defaultSpeed`.
    static func speed(for modelID: String) -> Double? {
        let value = defaults.double(forKey: SettingsKey.speedPrefix + modelID)
        return value > 0 ? value : nil
    }

    static func setSpeed(_ speed: Double?, for modelID: String) {
        defaults.set(speed, forKey: SettingsKey.speedPrefix + modelID)
    }
}
