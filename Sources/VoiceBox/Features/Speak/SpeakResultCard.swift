import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Player card for the latest generation: waveform with scrubbing, transport, stats and file actions.
struct SpeakResultCard: View {
    let generation: SpeakSession.Generation
    let isRegenerating: Bool
    let canRegenerate: Bool
    let onRegenerate: () -> Void

    @EnvironmentObject private var player: AudioPlayer
    @State private var fallbackSamples: [Float] = []
    @State private var exportError: String?

    private var url: URL { generation.result.audioURL }
    private var isCurrent: Bool { player.isCurrent(url) }
    private var isPlaying: Bool { isCurrent && player.isPlaying }
    private var duration: TimeInterval { isCurrent && player.duration > 0 ? player.duration : generation.result.duration }
    private var currentTime: TimeInterval { isCurrent ? player.currentTime : 0 }
    private var progress: Double { isCurrent ? player.progress : 0 }
    private var samples: [Float] { isCurrent && !player.samples.isEmpty ? player.samples : fallbackSamples }

    var body: some View {
        Card(padding: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                header
                HStack(spacing: Theme.Spacing.md) {
                    PlayPauseButton(isPlaying: isPlaying, size: 40) { player.toggle(url) }
                        .help(isPlaying ? "Pause (Space)" : "Play (Space)")
                    VStack(spacing: 4) {
                        WaveformView(samples: samples, progress: progress, barWidth: 2.5, spacing: 1.5) { fraction in
                            if !isCurrent { player.load(url) }
                            player.seek(toProgress: fraction)
                        }
                        .frame(height: 44)
                        .help("Click or drag to scrub")
                        HStack {
                            Text(Format.duration(currentTime))
                            Spacer()
                            Text(Format.duration(duration))
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }
                footer
                if let exportError {
                    InlineBanner(kind: .error, message: exportError, actionTitle: "Dismiss") { self.exportError = nil }
                }
            }
        }
        .task(id: url) {
            fallbackSamples = []
            fallbackSamples = await AudioPlayer.loadSamples(url: url, count: 160)
        }
        .contextMenu {
            Button("Save As…", action: saveAs)
            Button("Reveal in Finder", action: reveal)
            Button("Copy Text") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(generation.request.text, forType: .string)
            }
        }
    }

    // MARK: Header / footer

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
            Image(systemName: "waveform")
                .foregroundStyle(Theme.Colors.tts)
            Text(generation.request.modelName)
                .font(.headline)
            if let voice = generation.request.voiceName ?? generation.request.voice {
                Text("·").foregroundStyle(.tertiary)
                Text(voice).foregroundStyle(.secondary)
            }
            if generation.request.speed != 1 {
                ModelBadge(String(format: "%.2f×", generation.request.speed))
            }
            Spacer()
            if let stat = statText {
                Label(stat, systemImage: "bolt.fill")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
                    .help(realtimeHelp)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Text(generation.request.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(generation.request.text)
            Spacer(minLength: Theme.Spacing.md)
            if generation.historyID != nil {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .help("Saved to History")
            }
            Button(action: onRegenerate) {
                if isRegenerating {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Regenerate", systemImage: "arrow.clockwise")
                }
            }
            .disabled(!canRegenerate)
            .help("Generate again with the same text, model, voice and speed")
            Button(action: reveal) {
                Label("Reveal in Finder", systemImage: "folder")
            }
            .help("Show the audio file in Finder")
            Button(action: saveAs) {
                Label("Save As…", systemImage: "square.and.arrow.down")
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .help("Export as WAV (⇧⌘S)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.regular)
    }

    private var statText: String? {
        let result = generation.result
        guard result.generationSeconds > 0 else { return nil }
        return "\(Format.seconds(result.duration)) audio in \(Format.seconds(result.generationSeconds))"
    }

    private var realtimeHelp: String {
        guard let factor = generation.realtimeFactor else { return "Generation time" }
        return String(format: "%.1f× faster than real time", factor)
    }

    // MARK: Actions

    private func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func saveAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = SpeakSession.suggestedFileName(for: generation.request.text)
        panel.title = "Save Speech"
        panel.message = "Export the generated audio as a WAV file."
        let source = url
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destination = panel.url else { return }
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.copyItem(at: source, to: destination)
            } catch {
                exportError = "Couldn't save the file: \(error.localizedDescription)"
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }
}
