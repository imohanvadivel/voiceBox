import AppKit
import Foundation
import UniformTypeIdentifiers

/// Formats transcription results as plain text / SRT / WebVTT subtitles and saves them via NSSavePanel.
enum TranscriptExport {
    enum Format: String, CaseIterable, Identifiable {
        case text, srt, vtt

        var id: String { rawValue }
        var fileExtension: String {
            switch self {
            case .text: return "txt"
            case .srt: return "srt"
            case .vtt: return "vtt"
            }
        }
        var title: String {
            switch self {
            case .text: return "Plain Text (.txt)"
            case .srt: return "SubRip Subtitles (.srt)"
            case .vtt: return "WebVTT Subtitles (.vtt)"
            }
        }
        var contentType: UTType {
            UTType(filenameExtension: fileExtension) ?? .plainText
        }
        /// Subtitle formats need timestamped segments.
        var needsTimestamps: Bool { self != .text }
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
        var out = ""
        for (index, cue) in cues(result, fallbackDuration: fallbackDuration).enumerated() {
            out += "\(index + 1)\n"
            out += "\(srtTimestamp(cue.start)) --> \(srtTimestamp(cue.end))\n"
            out += cue.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
        }
        return out
    }

    /// WebVTT subtitles. Without segments, a single cue spanning the whole clip is produced.
    static func vtt(_ result: TranscriptionResult, fallbackDuration: Double? = nil) -> String {
        var out = "WEBVTT\n\n"
        for cue in cues(result, fallbackDuration: fallbackDuration) {
            out += "\(vttTimestamp(cue.start)) --> \(vttTimestamp(cue.end))\n"
            out += cue.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
        }
        return out
    }

    /// Text in the given format.
    static func contents(_ result: TranscriptionResult, format: Format, fallbackDuration: Double? = nil) -> String {
        switch format {
        case .text: return plainText(result)
        case .srt: return srt(result, fallbackDuration: fallbackDuration)
        case .vtt: return vtt(result, fallbackDuration: fallbackDuration)
        }
    }

    private static func cues(_ result: TranscriptionResult, fallbackDuration: Double?) -> [Segment] {
        let cues = (result.segments ?? []).filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        guard cues.isEmpty else { return repairedTimings(cues) }
        let end = result.durationSeconds ?? fallbackDuration ?? estimatedDuration(for: result.text)
        return [Segment(start: 0, end: max(end, 1), text: result.text)]
    }

    /// Shortest time a repaired cue stays on screen.
    static let minimumRepairedDuration = 0.5

    /// The model's timings, kept as they are when valid (word-level cues can be 0.2 s long). Only a
    /// cue that ends at or before its start gets a duration: half a second, cut off where the next
    /// cue starts so it never overlaps it.
    static func repairedTimings(_ cues: [Segment]) -> [Segment] {
        cues.enumerated().map { index, cue in
            guard !(cue.end > cue.start) else { return cue }
            var end = cue.start + minimumRepairedDuration
            if index + 1 < cues.count, cues[index + 1].start > cue.start {
                end = min(end, cues[index + 1].start)
            }
            var repaired = cue
            repaired.end = end
            return repaired
        }
    }

    /// "00:01:02.345"
    static func vttTimestamp(_ seconds: Double) -> String {
        srtTimestamp(seconds).replacingOccurrences(of: ",", with: ".")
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
        try contents(result, format: format, fallbackDuration: fallbackDuration)
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func sanitized(_ name: String) -> String {
        let base = (name as NSString).deletingPathExtension
        let cleaned = base.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        return cleaned.isEmpty ? "Transcript" : cleaned
    }
}
