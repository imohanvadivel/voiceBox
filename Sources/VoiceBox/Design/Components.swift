import SwiftUI

// MARK: - Formatting helpers

enum Format {
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f
    }()

    /// "327 MB"; returns "—" for nil.
    static func bytes(_ value: Int64?) -> String {
        guard let value else { return "—" }
        return byteFormatter.string(fromByteCount: value)
    }

    static func bytes(_ value: Int?) -> String { bytes(value.map(Int64.init)) }

    /// "1:05" / "1:02:03".
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "1.2s" style for generation timings.
    static func seconds(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        return seconds < 10 ? String(format: "%.1fs", seconds) : String(format: "%.0fs", seconds)
    }

    /// "12.3K", "1.2M".
    static func compactNumber(_ value: Int?) -> String {
        guard let value else { return "—" }
        let d = Double(value)
        switch d {
        case 1_000_000...: return String(format: "%.1fM", d / 1_000_000)
        case 1_000...: return String(format: "%.1fK", d / 1_000)
        default: return "\(value)"
        }
    }

}

/// Free-function alias for byte formatting.
func formatBytes(_ value: Int64?) -> String { Format.bytes(value) }

// MARK: - Containers

/// Bordered pane for grouped content in the dense look: chrome fill, 1px hairline, small radius.
struct DensePanel<Content: View>: View {
    var padding: CGFloat = Theme.Spacing.md
    @ViewBuilder var content: () -> Content

    init(padding: CGFloat = Theme.Spacing.md, @ViewBuilder content: @escaping () -> Content) {
        self.padding = padding
        self.content = content
    }

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .fill(Theme.Surface.chrome)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .strokeBorder(Theme.Surface.hairline)
            )
    }
}

// MARK: - Waveform

/// Bar waveform with playback progress. `samples` are 0...1. Tapping/dragging calls `onSeek` with a 0...1 fraction.
struct WaveformView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let samples: [Float]
    var progress: Double = 0
    var activeColor: Color = .accentColor
    var inactiveColor: Color = Color.primary.opacity(0.30)
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2
    var onSeek: ((Double) -> Void)?

    init(samples: [Float], progress: Double = 0, activeColor: Color = .accentColor,
         inactiveColor: Color = Color.primary.opacity(0.30), barWidth: CGFloat = 3, spacing: CGFloat = 2,
         onSeek: ((Double) -> Void)? = nil) {
        self.samples = samples
        self.progress = progress
        self.activeColor = activeColor
        self.inactiveColor = inactiveColor
        self.barWidth = barWidth
        self.spacing = spacing
        self.onSeek = onSeek
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(Int((geo.size.width + spacing) / (barWidth + spacing)), 1)
            let bars = Self.resample(samples, to: count)
            Canvas { ctx, size in
                let mid = size.height / 2
                let progressX = size.width * CGFloat(min(max(progress, 0), 1))
                for (i, value) in bars.enumerated() {
                    let x = CGFloat(i) * (barWidth + spacing)
                    let h = max(CGFloat(value) * size.height, 2)
                    let rect = CGRect(x: x, y: mid - h / 2, width: barWidth, height: h)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                    ctx.fill(path, with: .color(x + barWidth / 2 <= progressX ? activeColor : inactiveColor))
                }
            }
            // Leave the scrub target fixed while decoded peaks settle in.
            .opacity(samples.isEmpty ? 0.35 : 1)
            .scaleEffect(y: samples.isEmpty && !reduceMotion ? 0.18 : 1)
            .animation(reduceMotion ? nil : Theme.Animation.swap, value: samples.isEmpty)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard let onSeek, geo.size.width > 0 else { return }
                        onSeek(Double(min(max(value.location.x / geo.size.width, 0), 1)))
                    }
            )
        }
        .accessibilityElement()
        .accessibilityLabel("Waveform")
        .accessibilityValue("\(Int(progress * 100)) percent")
    }

    /// Resamples to `count` values by bucketed max; pads with a flat line when empty.
    static func resample(_ samples: [Float], to count: Int) -> [Float] {
        guard count > 0 else { return [] }
        guard !samples.isEmpty else { return Array(repeating: 0.04, count: count) }
        if samples.count == count { return samples }
        var out = [Float](repeating: 0, count: count)
        let ratio = Double(samples.count) / Double(count)
        for i in 0..<count {
            let start = Int(Double(i) * ratio)
            let end = max(min(Int(Double(i + 1) * ratio), samples.count), start + 1)
            var m: Float = 0
            for j in start..<min(end, samples.count) { m = max(m, samples[j]) }
            out[i] = m
        }
        return out
    }
}

/// Redraws `content` as the playback position moves, leaving the views around it alone.
struct PlaybackPositionReader<Content: View>: View {
    @ObservedObject var clock: PlaybackClock
    @ViewBuilder let content: (TimeInterval) -> Content

    var body: some View { content(clock.currentTime) }
}

/// Live input level bars (e.g. while recording). `levels` oldest → newest, 0...1.
struct LiveLevelView: View {
    let levels: [Float]
    var color: Color = .red

    var body: some View {
        WaveformView(samples: levels, progress: 1, activeColor: color)
            .animation(.linear(duration: 0.08), value: levels)
    }
}

// MARK: - Badges & pills

/// Small capsule tag, e.g. "Installed", "Recommended", "TTS".
struct ModelBadge: View {
    enum Style { case neutral, accent, success, warning, danger }

    let text: String
    var systemImage: String?
    var style: Style = .neutral

    init(_ text: String, systemImage: String? = nil, style: Style = .neutral) {
        self.text = text
        self.systemImage = systemImage
        self.style = style
    }

    private var color: Color {
        switch style {
        case .neutral: return .secondary
        case .accent: return .accentColor
        case .success: return Theme.Colors.success
        case .warning: return Theme.Colors.warning
        case .danger: return Theme.Colors.danger
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage).imageScale(.small) }
            Text(text)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: 3, style: .continuous).fill(color.opacity(0.14)))
        .fixedSize()
    }
}

/// Engine status indicator: colored dot + label.
struct StatusPill: View {
    let status: BackendStatus
    var compact: Bool = false

    private var color: Color {
        switch status {
        case .ready: return Theme.Colors.success
        case .starting, .installing: return Theme.Colors.warning
        case .failed: return Theme.Colors.danger
        case .stopped, .notInstalled: return .secondary
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            ZStack {
                if status.isBusy {
                    Circle().fill(color.opacity(0.35)).frame(width: 12, height: 12)
                        .modifier(PulseModifier())
                }
                Circle().fill(color).frame(width: 7, height: 7)
            }
            .frame(width: 12, height: 12)
            if !compact {
                Text(status.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, compact ? 0 : 8)
        .padding(.vertical, compact ? 0 : 4)
        .background {
            if !compact { Capsule().fill(Theme.Colors.subtleFill) }
        }
        .help(status.label)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(status.label)
    }
}

private struct PulseModifier: ViewModifier {
    @State private var on = false
    func body(content: Content) -> some View {
        content
            .scaleEffect(on ? 1.3 : 0.7)
            .opacity(on ? 0 : 1)
            .onAppear {
                withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) { on = true }
            }
    }
}

// MARK: - Misc

/// Inline error / info banner.
struct InlineBanner: View {
    enum Kind { case info, warning, error }
    let kind: Kind
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    private var symbol: String {
        switch kind {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch kind {
        case .info: return .accentColor
        case .warning: return Theme.Colors.warning
        case .error: return Theme.Colors.danger
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(message).font(Theme.Dense.ui).textSelection(.enabled)
                .foregroundStyle(Theme.Surface.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.compact)
                    .controlSize(.small)
            }
        }
        .font(Theme.Dense.ui)
        .padding(.horizontal, Theme.Spacing.sm + 2)
        .padding(.vertical, Theme.Spacing.sm)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous).fill(color.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous).strokeBorder(color.opacity(0.22)))
    }
}

/// Flat play/pause control in the toolbar-icon style: accent glyph on a subtle fill, hover highlight.
struct PlayPauseButton: View {
    let isPlaying: Bool
    var size: CGFloat = 26
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(ToolbarIconButtonStyle(isActive: true, size: size))
        .help(isPlaying ? "Pause" : "Play")
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
    }
}
