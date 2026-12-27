import SwiftUI

// MARK: - Language names

enum LanguageNames {
    private static let overrides: [String: String] = [
        "en-us": "American English", "en-gb": "British English", "en-ca": "Canadian English",
        "en-in": "Indian English", "pt-br": "Brazilian Portuguese", "fr-fr": "French",
        "zh": "Mandarin Chinese", "multilingual": "Multilingual",
    ]

    /// "en-us" → "American English", "de" → "German", nil → "Other".
    static func display(_ code: String?) -> String {
        guard let code, !code.isEmpty else { return "Other" }
        let key = code.lowercased()
        if let name = overrides[key] { return name }
        let identifier = key.replacingOccurrences(of: "_", with: "-")
        return Locale(identifier: "en").localizedString(forIdentifier: identifier)?.capitalized ?? code
    }

    /// Short label for compact lists: "EN", "DE".
    static func short(_ code: String) -> String {
        code.split(separator: "-").first.map { $0.uppercased() } ?? code.uppercased()
    }
}
