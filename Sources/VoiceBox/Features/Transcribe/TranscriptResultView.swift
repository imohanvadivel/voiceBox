import AppKit
import SwiftUI

/// Transcript card: header with stats + actions, then either selectable full text or a segment list.
struct TranscriptResultView: View {
    let output: TranscribeSession.Output
    let fallbackDuration: Double?
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var app: AppState
    @AppStorage(TranscribeSettingsKey.resultMode) private var modeRaw = Mode.text.rawValue
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    enum Mode: String, CaseIterable, Identifiable {
        case text, segments
        var id: String { rawValue }
        var title: String { self == .text ? "Text" : "Segments" }
    }

    private var segments: [Segment] {
        (output.result.segments ?? []).filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    private var hasSegments: Bool { !segments.isEmpty }
    private var mode: Mode { hasSegments ? (Mode(rawValue: modeRaw) ?? .text) : .text }
    private var text: String { output.result.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, Theme.Spacing.lg)
                .padding(.vertical, Theme.Spacing.md)
            Divider()
            Group {
                switch mode {
                case .text: textBody
                case .segments: segmentList
                }
            }
            .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
        }
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous).fill(.background.secondary)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous).strokeBorder(Theme.Colors.subtleStroke)
        )
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: 3) {
                Text(output.options.translate ? "Translation" : "Transcript")
                    .font(Theme.Typography.headline)
                HStack(spacing: Theme.Spacing.xs) {
                    ForEach(stats, id: \.self) { stat in
                        Text(stat)
                        if stat != stats.last { Text("·") }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.sm)

            if hasSegments {
                Picker("View", selection: $modeRaw) {
                    ForEach(Mode.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Show the full text or timestamped segments")
            }

            Button(action: copy) {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.secondary)
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .help("Copy transcript (⇧⌘C)")

            Menu {
                Button("Plain Text (.txt)…") { export(.text) }
                Button("Subtitles (.srt)…") { export(.srt) }
                if hasSegments {
                    Divider()
                    Button("Copy with Timestamps") {
                        setPasteboard(TranscriptExport.plainText(output.result, timestamps: true))
                        flashCopied()
                    }
                    Button("Copy as SRT") {
                        setPasteboard(TranscriptExport.srt(output.result, fallbackDuration: fallbackDuration))
                        flashCopied()
                    }
                }
                if output.historyEntryID != nil {
                    Divider()
                    Button("Show in History") { app.selectedSection = .history }
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Export as text or subtitles")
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
        out.append(app.model(id: output.modelID)?.name ?? output.modelID)
        return out
    }

    // MARK: Bodies

    private var textBody: some View {
        ScrollView {
            Text(text)
                .font(Theme.Typography.editor)
                .lineSpacing(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.Spacing.lg)
        }
        .frame(minHeight: 160, maxHeight: 420)
    }

    private var segmentList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                        SegmentRow(segment: segment,
                                   isActive: isActive(segment, index: index),
                                   onPlay: { play(from: segment) })
                            .id(index)
                    }
                }
                .padding(Theme.Spacing.sm)
            }
            .frame(minHeight: 160, maxHeight: 420)
            .onChange(of: activeIndex) { _, newValue in
                guard let newValue, player.isPlaying else { return }
                withAnimation(Theme.Animation.standard) { proxy.scrollTo(newValue, anchor: .center) }
            }
        }
    }

    private var isPlayingOutput: Bool { player.isCurrent(output.inputURL) }

    private var activeIndex: Int? {
        guard isPlayingOutput, player.isPlaying || player.currentTime > 0 else { return nil }
        let t = player.currentTime
        return segments.firstIndex { t >= $0.start && t < $0.end }
    }

    private func isActive(_ segment: Segment, index: Int) -> Bool {
        activeIndex == index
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
            app.report(error, context: "Export failed")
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
                        .font(.caption.monospacedDigit().weight(.medium))
                }
                .foregroundStyle(isActive ? Theme.Colors.stt : Color.secondary)
                .frame(width: 64, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("Play from \(TranscriptExport.clock(segment.start))")

            Text(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.system(size: 14))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.Spacing.sm)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                .fill(isActive ? Theme.Colors.stt.opacity(0.12) : (hovering ? Theme.Colors.subtleFill : .clear))
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: onPlay)
        .animation(Theme.Animation.quick, value: isActive)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Play from here", onPlay)
    }
}
