import AppKit
import SwiftUI

/// Transcript pane: a slim header (title, stats, Copy, Export) over a hairline, then the text in the
/// editor font — or, when timestamps were requested, the timestamped segments (click one to replay).
struct TranscriptResultView: View {
    let output: TranscribeSession.Output
    let fallbackDuration: Double?
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var app: AppState
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    private var segments: [Segment] {
        (output.result.segments ?? []).filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    private var hasSegments: Bool { output.options.timestamps && !segments.isEmpty }
    private var text: String { output.result.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, Theme.Spacing.md)
                .frame(height: 30)
            Hairline()
            Group {
                if hasSegments { segmentList } else { textBody }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Theme.Surface.canvas)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Text(output.options.translate ? "Translation" : "Transcript")
                .font(Theme.Dense.uiMedium)
                .foregroundStyle(Theme.Surface.textPrimary)
            Text(stats.joined(separator: " · "))
                .font(Theme.Dense.digits)
                .foregroundStyle(Theme.Surface.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Theme.Spacing.sm)

            Button(action: copy) {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.compact)
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .help("Copy the transcript (⇧⌘C)")

            Menu {
                ForEach(TranscriptExport.Format.allCases.filter { hasSegments || !$0.needsTimestamps }) { format in
                    Button("\(format.title)…") { export(format) }
                }
                if hasSegments {
                    Divider()
                    Button("Copy with Timestamps") {
                        setPasteboard(TranscriptExport.plainText(output.result, timestamps: true))
                        flashCopied()
                    }
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .font(Theme.Dense.ui)
            .fixedSize()
            .help(hasSegments ? "Save as text or subtitles" : "Save as a text file. Turn on Timestamps for subtitles.")
        }
    }

    private var stats: [String] {
        var out: [String] = []
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        out.append("\(words) word\(words == 1 ? "" : "s")")
        if let lang = TranscribeLanguage.name(for: output.result.language) {
            out.append(output.options.language.isEmpty ? "\(lang) (detected)" : lang)
        }
        if let d = output.result.durationSeconds ?? fallbackDuration { out.append(Format.duration(d)) }
        if let g = output.result.generationSeconds { out.append("in \(Format.seconds(g))") }
        return out
    }

    // MARK: Bodies

    private var textBody: some View {
        ScrollView {
            Text(text)
                .font(Theme.Dense.editor)
                .lineSpacing(SpeechTextEditor.lineSpacing)
                .foregroundStyle(Theme.Surface.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, SpeechTextEditor.insets.width)
                .padding(.vertical, SpeechTextEditor.insets.height)
        }
    }

    /// Redraws with the playback position (to highlight the segment being played); the rest of the
    /// pane doesn't.
    private var segmentList: some View {
        PlaybackPositionReader(clock: player.clock) { time in
            segmentScroller(activeIndex: activeIndex(at: time))
        }
    }

    private func segmentScroller(activeIndex: Int?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                        SegmentRow(segment: segment,
                                   isActive: activeIndex == index,
                                   onPlay: { play(from: segment) })
                            .id(index)
                    }
                }
                .padding(.horizontal, Theme.Spacing.sm)
                .padding(.vertical, Theme.Spacing.sm)
            }
            .onChange(of: activeIndex) { _, newValue in
                guard let newValue, player.isPlaying else { return }
                withAnimation(Theme.Animation.standard) { proxy.scrollTo(newValue, anchor: .center) }
            }
        }
    }

    private var isPlayingOutput: Bool { player.isCurrent(output.inputURL) }

    private func activeIndex(at time: TimeInterval) -> Int? {
        guard isPlayingOutput, player.isPlaying || time > 0 else { return nil }
        return segments.firstIndex { time >= $0.start && time < $0.end }
    }

    // MARK: Actions

    private func play(from segment: Segment) {
        let url = output.inputURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if !player.isCurrent(url) { player.load(url) }
        player.seek(to: segment.start)
        player.play()
    }

    private func copy() {
        setPasteboard(text)
        flashCopied()
    }

    private func setPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func flashCopied() {
        withAnimation(Theme.Animation.quick) { copied = true }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Animation.quick) { copied = false }
        }
    }

    private func export(_ format: TranscriptExport.Format) {
        let base = TranscribeSession.shared.input?.displayName ?? "Transcript"
        do {
            try TranscriptExport.save(output.result, format: format, suggestedName: base,
                                      fallbackDuration: fallbackDuration)
        } catch {
            app.report(error, context: "Couldn't save the transcript")
        }
    }
}

/// One timestamped segment. Clicking plays the source audio from the segment start.
private struct SegmentRow: View {
    let segment: Segment
    let isActive: Bool
    let onPlay: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
            Button(action: onPlay) {
                HStack(spacing: 4) {
                    Image(systemName: isActive ? "speaker.wave.2.fill" : "play.fill")
                        .font(.system(size: 9, weight: .bold))
                        .opacity(hovering || isActive ? 1 : 0)
                        .frame(width: 12)
                    Text(TranscriptExport.clock(segment.start))
                        .font(Theme.Dense.digits)
                }
                .foregroundStyle(isActive ? Color.accentColor : Theme.Surface.textSecondary)
                .frame(width: 60, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("Play from \(TranscriptExport.clock(segment.start))")

            Text(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(Theme.Dense.editor)
                .foregroundStyle(Theme.Surface.textPrimary)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.Spacing.sm)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                .fill(isActive ? Color.accentColor.opacity(0.12) : (hovering ? Theme.Surface.selection.opacity(0.5) : .clear))
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: onPlay)
        .animation(Theme.Animation.quick, value: isActive)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Play from here", onPlay)
    }
}
