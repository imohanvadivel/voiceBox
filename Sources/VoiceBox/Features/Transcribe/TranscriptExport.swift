import AppKit
import Foundation
import UniformTypeIdentifiers

/// Formats transcription results as plain text / SubRip subtitles and saves them via NSSavePanel.
enum TranscriptExport {
    enum Format: String, CaseIterable, Identifiable {
        case text, srt

        var id: String { rawValue }
        var fileExtension: String { self == .text ? "txt" : "srt" }
        var title: String { self == .text ? "Plain Text (.txt)" : "Subtitles (.srt)" }
        var contentType: UTType {
            self == .text ? .plainText : (UTType(filenameExtension: "srt") ?? .plainText)
        }
    }

    // MARK: Formatting

    /// Plain transcript. With `timestamps`, each segment is prefixed with `[m:ss]`.
    static func plainText(_ result: TranscriptionResult, timestamps: Bool = false) -> String {
        let segments = result.segments ?? []
        guard timestamps, !segments.isEmpty else {
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        }
        return segments
            .map { "[\(clock($0.start))] \($0.text.trimmingCharacters(in: .whitespacesAndNewlines))" }
            .joined(separator: "\n") + "\n"
    }

    /// SubRip subtitles. Without segments, a single cue spanning the whole clip is produced.
    static func srt(_ result: TranscriptionResult, fallbackDuration: Double? = nil) -> String {
        var cues = (result.segments ?? []).filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        if cues.isEmpty {
            let end = result.durationSeconds ?? fallbackDuration ?? estimatedDuration(for: result.text)
            cues = [Segment(start: 0, end: max(end, 1), text: result.text)]
        }
        var out = ""
        for (index, cue) in cues.enumerated() {
            let end = max(cue.end, cue.start + 0.5)
            out += "\(index + 1)\n"
            out += "\(srtTimestamp(cue.start)) --> \(srtTimestamp(end))\n"
            out += cue.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
        }
        return out
    }

    /// "00:01:02,345"
    static func srtTimestamp(_ seconds: Double) -> String {
        let ms = Int((max(seconds, 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000)
    }

    /// "1:02" or "1:02:03" for segment labels.
    static func clock(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private static func estimatedDuration(for text: String) -> Double {
        // ~2.5 words per second of speech.
        Double(text.split(separator: " ").count) / 2.5
    }

    // MARK: Saving

    /// Shows a save panel and writes the transcript. Returns the written URL, or nil if cancelled.
    @MainActor
    @discardableResult
    static func save(_ result: TranscriptionResult, format: Format, suggestedName: String,
                     fallbackDuration: Double?) throws -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export Transcript"
        panel.prompt = "Export"
        panel.allowedContentTypes = [format.contentType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "\(sanitized(suggestedName)).\(format.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let contents = format == .text ? plainText(result) : srt(result, fallbackDuration: fallbackDuration)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func sanitized(_ name: String) -> String {
        let base = (name as NSString).deletingPathExtension
        let cleaned = base.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        return cleaned.isEmpty ? "Transcript" : cleaned
    }
}
