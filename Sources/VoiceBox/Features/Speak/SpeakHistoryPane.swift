import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Speak panel's right-hand pane, always shown: every take, newest first.
///
/// - Generating: an animated row at the top — a stop button and a placeholder waveform that fills
///   left to right with the estimated progress (while a released model reloads, a highlight sweeps
///   the empty bars). The finished take replaces it in place.
/// - Each take: play/pause, its waveform (click or drag to scrub) and time; the start of its text;
///   model, voice and speed, with its age, or Download and Delete while hovered or playing.
/// - No takes yet: a one-line hint.
struct SpeakHistoryPane: View {
    /// The request being generated, or nil when idle.
    let pending: SpeakSession.Request?
    /// The model is being reloaded before generation starts.
    var isLoadingModel = false
    let startedAt: Date
    let expectedSeconds: Double
    let onCancel: () -> Void

    @EnvironmentObject private var history: HistoryStore
    @EnvironmentObject private var player: AudioPlayer
    @ObservedObject private var session = SpeakSession.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingClear = false
    @State private var exportError: String?

    private var takes: [HistoryEntry] { Self.takes(in: history) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            list.overlay {
                if takes.isEmpty && pending == nil { emptyState }
            }
            if let exportError {
                PaneNotice(kind: .error, message: exportError, onDismiss: { self.exportError = nil })
            }
        }
        .frame(width: Metrics.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.Surface.canvas)
        .background(downloadShortcut)
        .confirmationDialog("Delete all \(takes.count) takes?", isPresented: $confirmingClear) {
            Button("Delete All", role: .destructive) {
                withAnimation(reduceMotion ? nil : Theme.Animation.standard) {
                    session.deleteAllTakes(history: history, player: player)
                }
            }
        } message: {
            Text("Their audio files are deleted. Downloaded copies are not affected.")
        }
    }

    /// Speech takes that have audio, newest first.
    static func takes(in history: HistoryStore) -> [HistoryEntry] {
        history.entries(of: .tts).filter { $0.audioPath != nil }
    }

    /// The take Space and ⇧⌘S act on: the one in the player, else the newest.
    static func activeTake(in history: HistoryStore, player: AudioPlayer) -> HistoryEntry? {
        let takes = takes(in: history)
        return takes.first { player.isCurrent($0.audioURL) } ?? takes.first
    }

    private var activeID: UUID? { Self.activeTake(in: history, player: player)?.id }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text("History")
                .font(Theme.Dense.uiMedium)
            if !takes.isEmpty {
                Text(takes.count.formatted())
                    .font(Theme.Dense.digits)
                    .foregroundStyle(Theme.Surface.textTertiary)
            }
            Spacer(minLength: Theme.Spacing.sm)
            Menu {
                Button("Delete All Takes…", role: .destructive) { confirmingClear = true }
                    .disabled(takes.isEmpty)
                Button("Show in Finder") { NSWorkspace.shared.open(history.directory) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(ToolbarIconButtonStyle(size: 22))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("History options")
            .accessibilityLabel("History options")
        }
        .padding(.leading, Theme.Spacing.md)
        .padding(.trailing, Theme.Spacing.sm)
        .frame(height: Metrics.headerHeight)
    }

    private var emptyState: some View {
        VStack(spacing: Theme.Spacing.xs) {
            Image(systemName: "waveform")
                .font(.system(size: 20))
                .foregroundStyle(Theme.Surface.textTertiary)
                .padding(.bottom, Theme.Spacing.xs)
            Text("No takes yet")
                .font(Theme.Dense.uiMedium)
                .foregroundStyle(Theme.Surface.textSecondary)
            Text("Press Generate or ⌘↩. Every take is kept here.")
                .font(Theme.Dense.small)
                .foregroundStyle(Theme.Surface.textTertiary)
                .multilineTextAlignment(.center)
        }
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }

    // MARK: List

    enum Row: Identifiable {
        case generating(SpeakSession.Request)
        case complete(HistoryEntry)

        var id: UUID {
            switch self {
            case .generating(let request): request.id
            case .complete(let entry): entry.id
            }
        }
    }

    private var rows: [Row] {
        var rows = takes.map(Row.complete)
        if let pending, rows.first?.id != pending.id { rows.insert(.generating(pending), at: 0) }
        return rows
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.topID)
                    ForEach(rows) { row in
                        ZStack {
                            switch row {
                            case .generating(let request):
                                PendingTakeRow(request: request, isLoadingModel: isLoadingModel, startedAt: startedAt,
                                               expectedSeconds: expectedSeconds, onCancel: onCancel)
                                    .transition(.opacity)
                            case .complete(let entry):
                                TakeRow(entry: entry, onSave: { save(entry) })
                                    .transition(.opacity)
                            }
                        }
                        .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : Theme.Animation.swap, value: pending?.id)
            }
            // Scroll once at the start. Finishing the take must never move the viewport.
            .onChange(of: pending?.id) { _, id in
                guard id != nil else { return }
                withAnimation(reduceMotion ? nil : Theme.Animation.swap) { proxy.scrollTo(Self.topID, anchor: .top) }
            }
        }
    }

    private static let topID = "top"

    /// ⇧⌘S downloads the active take; a zero-size button carries the shortcut for the whole pane.
    private var downloadShortcut: some View {
        Button("Download") {
            if let take = Self.activeTake(in: history, player: player) { save(take) }
        }
        .keyboardShortcut("s", modifiers: [.command, .shift])
        .disabled(activeID == nil)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func save(_ entry: HistoryEntry) {
        guard let source = entry.audioURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = SpeakSession.suggestedFileName(for: entry.text)
        panel.title = "Download Speech"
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

    /// Shared metrics so the placeholder and the real waveforms line up bar for bar.
    enum Metrics {
        static let width: CGFloat = 300
        static let headerHeight: CGFloat = 34
        static let control: CGFloat = 26
        static let timeWidth: CGFloat = 68
        static let waveformHeight: CGFloat = 24
        static let barWidth: CGFloat = 2
        static let barSpacing: CGFloat = 1.5
        static let rowPadding = EdgeInsets(top: 10, leading: Theme.Spacing.md, bottom: 10, trailing: Theme.Spacing.md)
    }
}

// MARK: - Generating

private struct PendingTakeRow: View {
    let request: SpeakSession.Request
    let isLoadingModel: Bool
    let startedAt: Date
    let expectedSeconds: Double
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var windowVisible = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Runs only while this row exists (i.e. while generating), and pauses when the window
            // is hidden or fully covered. Reduce Motion drops to two calm updates per second.
            TimelineView(.animation(minimumInterval: reduceMotion ? 0.5 : 1.0 / 30, paused: !windowVisible)) { context in
                let elapsed = max(context.date.timeIntervalSince(startedAt), 0)
                let progress = isLoadingModel ? 0 : SpeakSession.estimatedProgress(elapsed: elapsed, expected: expectedSeconds)
                HStack(spacing: Theme.Spacing.sm) {
                    Button(action: onCancel) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.Surface.textSecondary)
                            .frame(width: SpeakHistoryPane.Metrics.control, height: SpeakHistoryPane.Metrics.control)
                            .background(Circle().fill(Theme.Surface.selection))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .help("Stop generating (Esc)")
                    .accessibilityLabel("Stop generating")

                    GenerationWaveform(progress: progress,
                                       time: context.date.timeIntervalSinceReferenceDate,
                                       animated: !reduceMotion, sweeping: isLoadingModel)
                        .frame(height: SpeakHistoryPane.Metrics.waveformHeight)
                        .accessibilityElement()
                        .accessibilityLabel(isLoadingModel ? "Loading the model" : "Generating speech")
                        .accessibilityValue("\(Int(progress * 100)) percent")

                    Text(Format.duration(elapsed))
                        .font(Theme.Dense.digits)
                        .foregroundStyle(Theme.Surface.textSecondary)
                        .fixedSize()
                        .frame(minWidth: SpeakHistoryPane.Metrics.timeWidth, alignment: .trailing)
                }
            }
            Text(request.text)
                .font(Theme.Dense.ui)
                .foregroundStyle(Theme.Surface.textSecondary)
                .lineLimit(2)
                .truncationMode(.tail)
            HStack(spacing: 5) {
                Image(systemName: "waveform")
                    .symbolEffect(.variableColor.iterative.dimInactiveLayers, isActive: !reduceMotion)
                    .foregroundStyle(Color.accentColor)
                Text(isLoadingModel ? "Loading \(request.modelName)…" : "Generating…")
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .lineLimit(1)
            }
            .font(Theme.Dense.small)
            .frame(height: 20)
        }
        .padding(SpeakHistoryPane.Metrics.rowPadding)
        .background(Color.accentColor.opacity(0.06))
        .overlay(alignment: .bottom) { Hairline() }
        .background(WindowVisibilityReader(isVisible: $windowVisible))
    }
}

/// Placeholder waveform drawn in one `Canvas`. Bars behind the progress head stand at a fixed,
/// speech-like envelope; bars in a narrow band at the head rise (with a slight overshoot) and settle;
/// bars ahead lie flat. A soft highlight breathes at the leading edge. Every bar height is a pure
/// function of `progress`, so there is no jitter, and the animation is as smooth as the progress.
struct GenerationWaveform: View {
    let progress: Double
    let time: TimeInterval
    /// False with Reduce Motion: no overshoot and no shimmer.
    var animated = true
    /// Nothing generated yet (the model is loading): the highlight sweeps across instead of
    /// breathing at the progress head.
    var sweeping = false

    /// Deterministic envelope: syllable-sized swells with fine detail and occasional word gaps.
    static let envelope: [Float] = (0..<240).map { i in
        let x = Double(i)
        let hash = (sin(x * 12.9898) * 43758.5453).truncatingRemainder(dividingBy: 1)
        let detail = abs(hash)
        let swell = 0.55 + 0.45 * sin(x * 0.23 + 0.6)
        let gap = sin(x * 0.071 + 1.3) > 0.93 ? 0.25 : 1.0
        return Float(min(max(swell * (0.45 + 0.55 * detail) * gap, 0.1), 1))
    }

    private static let baseline: CGFloat = 0.06
    /// Width of the rising band, as a fraction of the waveform.
    private static let band: Double = 0.06

    var body: some View {
        Canvas { ctx, size in
            let barWidth = SpeakHistoryPane.Metrics.barWidth
            let step = barWidth + SpeakHistoryPane.Metrics.barSpacing
            let count = max(Int((size.width + SpeakHistoryPane.Metrics.barSpacing) / step), 1)
            let head = min(max(progress, 0), 1)
            let mid = size.height / 2
            var filled = Path()
            var rising: [(Path, Double)] = []
            var flat = Path()
            for i in 0..<count {
                let x = CGFloat(i) * step
                let position = Double(x + barWidth / 2) / Double(max(size.width, 1))
                let target = CGFloat(Self.envelope[min(Int(position * Double(Self.envelope.count)), Self.envelope.count - 1)])
                let d = (head - position) / Self.band
                let height: CGFloat
                if d >= 1 {
                    height = target
                } else if d > 0 {
                    let s = CGFloat(d * d * (3 - 2 * d)) // smoothstep
                    let overshoot: CGFloat = animated ? 1 + 0.18 * sin(.pi * s) : 1
                    height = Self.baseline + (target * overshoot - Self.baseline) * s
                } else {
                    height = Self.baseline
                }
                let h = max(height * size.height, 2)
                let bar = Path(roundedRect: CGRect(x: x, y: mid - h / 2, width: barWidth, height: h),
                               cornerRadius: barWidth / 2)
                if d >= 1 { filled.addPath(bar) } else if d > 0 { rising.append((bar, d)) } else { flat.addPath(bar) }
            }
            ctx.fill(flat, with: .color(Color.primary.opacity(0.18)))
            ctx.fill(filled, with: .color(.accentColor))
            for (bar, d) in rising {
                ctx.fill(bar, with: .color(Color.accentColor.opacity(0.35 + 0.65 * d)))
            }
            if animated {
                let pulse = sweeping ? 1 : 0.5 + 0.5 * sin(time * 2 * .pi / 1.6)
                let sweep = CGFloat(time.truncatingRemainder(dividingBy: 1.6) / 1.6)
                let headX = sweeping ? (size.width + 36) * sweep : size.width * CGFloat(head)
                let glow = CGRect(x: headX - 28, y: 0, width: 36, height: size.height)
                ctx.fill(Path(glow), with: .linearGradient(
                    Gradient(colors: [.clear, Color.accentColor.opacity(0.10 + 0.12 * pulse), .clear]),
                    startPoint: CGPoint(x: glow.minX, y: mid), endPoint: CGPoint(x: glow.maxX, y: mid)))
            }
        }
    }
}

// MARK: - Take

/// One finished take: play/pause, a scrubbable waveform, its text and details.
private struct TakeRow: View {
    let entry: HistoryEntry
    let onSave: () -> Void

    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var history: HistoryStore
    @ObservedObject private var session = SpeakSession.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var peaks: [Float] = []
    @State private var hovering = false

    private func deleteTake() {
        withAnimation(reduceMotion ? nil : Theme.Animation.standard) {
            session.delete(entry, history: history, player: player)
        }
    }

    private var url: URL { entry.audioURL ?? URL(fileURLWithPath: "/dev/null") }
    private var isCurrent: Bool { player.isCurrent(url) }
    private var isPlaying: Bool { isCurrent && player.isPlaying }
    private var duration: TimeInterval { isCurrent && player.duration > 0 ? player.duration : entry.duration ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.Spacing.sm) {
                PlayPauseButton(isPlaying: isPlaying, size: SpeakHistoryPane.Metrics.control) { player.toggle(url) }
                    .help(isPlaying ? "Pause (Space)" : "Play (Space)")
                if isCurrent {
                    // Only the take in the player redraws as playback moves.
                    PlaybackPositionReader(clock: player.clock) { time in
                        waveform(progress: duration > 0 ? time / duration : 0)
                        timeLabel("\(Format.duration(time)) / \(Format.duration(duration))")
                    }
                } else {
                    waveform(progress: 0)
                    timeLabel(Format.duration(duration))
                }
            }
            Text(entry.text)
                .font(Theme.Dense.ui)
                .foregroundStyle(isCurrent ? Theme.Surface.textPrimary : Theme.Surface.textSecondary)
                .lineLimit(2)
                .truncationMode(.tail)
                .help(entry.text.count > 120 ? String(entry.text.prefix(400)) : entry.text)
            HStack(spacing: Theme.Spacing.xs) {
                Text(detail)
                    .foregroundStyle(Theme.Surface.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Theme.Spacing.xs)
                if hovering || isCurrent {
                    Button(action: onSave) { Image(systemName: "arrow.down.to.line") }
                        .buttonStyle(ToolbarIconButtonStyle(size: 20))
                        .help("Download as a WAV file")
                        .accessibilityLabel("Download")
                    Button { deleteTake() } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(ToolbarIconButtonStyle(size: 20))
                    .help("Delete this take")
                    .accessibilityLabel("Delete")
                } else {
                    Text(entry.createdAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))
                        .foregroundStyle(Theme.Surface.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .font(Theme.Dense.small)
            .frame(height: 20)
        }
        .padding(SpeakHistoryPane.Metrics.rowPadding)
        .background(isCurrent ? Theme.Surface.selection.opacity(0.35)
                              : hovering ? Theme.Colors.subtleFill : Color.clear)
        .overlay(alignment: .bottom) { Hairline() }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Button(isPlaying ? "Pause" : "Play") { player.toggle(url) }
            Button("Use This Text") { session.useText(entry.text) }
            Button("Copy Text") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.text, forType: .string)
            }
            Divider()
            Button("Download…", action: onSave)
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Divider()
            Button("Delete", role: .destructive) { deleteTake() }
        }
        .task(id: url) { peaks = await TakePeaks.peaks(for: url) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Take: \(entry.text.prefix(80))")
    }

    private func waveform(progress: Double) -> some View {
        WaveformView(samples: peaks, progress: progress,
                     barWidth: SpeakHistoryPane.Metrics.barWidth,
                     spacing: SpeakHistoryPane.Metrics.barSpacing) { fraction in
            if !isCurrent { player.load(url) }
            player.seek(toProgress: fraction)
        }
        .frame(height: SpeakHistoryPane.Metrics.waveformHeight)
        .help("Click or drag to scrub")
    }

    private func timeLabel(_ text: String) -> some View {
        Text(text)
            .font(Theme.Dense.digits)
            .foregroundStyle(Theme.Surface.textSecondary)
            .fixedSize()
            .frame(minWidth: SpeakHistoryPane.Metrics.timeWidth, alignment: .trailing)
    }

    /// Model, voice and non-default speed.
    private var detail: String {
        var parts = [app.model(id: entry.modelID)?.name ?? entry.modelID.components(separatedBy: "/").last ?? entry.modelID]
        // Older takes have only the voice ID until the model's voices load.
        let voice = entry.voiceName
            ?? session.voices(for: entry.modelID).first { $0.id == entry.voice }?.name
            ?? entry.voice
        if let voice { parts.append(voice) }
        if let speed = entry.speed, speed != 1 { parts.append(SpeakView.speedLabel(speed)) }
        return parts.joined(separator: " · ")
    }
}

/// Waveform peaks per take, kept for the most recent takes so scrolling doesn't decode them again.
@MainActor
private enum TakePeaks {
    private static var cache = BoundedCache<URL, [Float]>(capacity: 64)

    static func peaks(for url: URL) async -> [Float] {
        if let cached = cache[url] { return cached }
        let peaks = await AudioPlayer.loadSamples(url: url, count: 96)
        if !peaks.isEmpty, !Task.isCancelled { cache[url] = peaks }
        return peaks
    }
}

// MARK: - Window visibility

/// Reports whether the hosting window is on screen and not fully covered, so animations can pause.
private struct WindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = { visible in
            DispatchQueue.main.async { if isVisible != visible { isVisible = visible } }
        }
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {}

    static func dismantleNSView(_ view: ObserverView, coordinator: ()) {
        view.onChange = nil
    }

    final class ObserverView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in self?.report() }
            report()
        }

        private func report() {
            guard let window else { return }
            onChange?(window.occlusionState.contains(.visible))
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
