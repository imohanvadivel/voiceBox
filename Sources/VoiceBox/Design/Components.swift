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

    static func relativeDate(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: Date())
    }
}

/// Free-function alias for byte formatting.
func formatBytes(_ value: Int64?) -> String { Format.bytes(value) }

// MARK: - Buttons

/// Prominent filled button. Usage: `Button("Generate") {}.buttonStyle(PrimaryButtonStyle())`
struct PrimaryButtonStyle: ButtonStyle {
    var isLoading: Bool = false
    var tint: Color = .accentColor
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            if isLoading {
                ProgressView().controlSize(.small).tint(.white)
            }
            configuration.label
        }
        .font(.system(.body, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
        .frame(minHeight: 32)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                .fill(tint.opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4))
        )
        .scaleEffect(configuration.isPressed ? 0.98 : 1)
        .animation(Theme.Animation.quick, value: configuration.isPressed)
        .contentShape(Rectangle())
    }
}

/// Subtle tinted secondary button.
struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(.body, weight: .medium))
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.xs + 2)
            .frame(minHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.sm + 2, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.06))
            )
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
    static func primary(isLoading: Bool, tint: Color = .accentColor) -> PrimaryButtonStyle {
        PrimaryButtonStyle(isLoading: isLoading, tint: tint)
    }
}

extension ButtonStyle where Self == SecondaryButtonStyle {
    static var secondary: SecondaryButtonStyle { SecondaryButtonStyle() }
}

/// Primary button convenience view.
struct PrimaryButton: View {
    let title: String
    var systemImage: String?
    var isLoading: Bool = false
    let action: () -> Void

    init(_ title: String, systemImage: String? = nil, isLoading: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.isLoading = isLoading
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            if let systemImage, !isLoading {
                Label(title, systemImage: systemImage)
            } else {
                Text(title)
            }
        }
        .buttonStyle(PrimaryButtonStyle(isLoading: isLoading))
    }
}

// MARK: - Containers

/// Rounded material card.
struct Card<Content: View>: View {
    var padding: CGFloat = Theme.Spacing.lg
    @ViewBuilder var content: () -> Content

    init(padding: CGFloat = Theme.Spacing.lg, @ViewBuilder content: @escaping () -> Content) {
        self.padding = padding
        self.content = content
    }

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .fill(.background.secondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Colors.subtleStroke)
            )
    }
}

extension View {
    /// Applies the Card look to any view.
    func cardStyle(padding: CGFloat = Theme.Spacing.lg) -> some View {
        Card(padding: padding) { self }
    }
}

/// Section header with optional trailing accessory.
struct SectionHeader<Accessory: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var accessory: () -> Accessory

    init(_ title: String, subtitle: String? = nil, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.Typography.headline)
                if let subtitle {
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            accessory()
        }
    }
}

// MARK: - Empty state

struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    init(symbol: String, title: String, message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.md) {
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tertiary)
                .symbolRenderingMode(.hierarchical)
                .padding(.bottom, Theme.Spacing.xs)
            Text(title)
                .font(Theme.Typography.title)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(PrimaryButtonStyle())
                    .padding(.top, Theme.Spacing.sm)
            }
        }
        .padding(Theme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Waveform

/// Bar waveform with playback progress. `samples` are 0...1. Tapping/dragging calls `onSeek` with a 0...1 fraction.
struct WaveformView: View {
    let samples: [Float]
    var progress: Double = 0
    var activeColor: Color = .accentColor
    var inactiveColor: Color = Color.primary.opacity(0.18)
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 2
    var onSeek: ((Double) -> Void)?

    init(samples: [Float], progress: Double = 0, activeColor: Color = .accentColor,
         inactiveColor: Color = Color.primary.opacity(0.18), barWidth: CGFloat = 3, spacing: CGFloat = 2,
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
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.12)))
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

/// Thin progress bar with label, used for downloads.
struct DownloadProgressView: View {
    let job: DownloadJob
    var onCancel: (() -> Void)?

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            ProgressView(value: job.fractionCompleted)
                .progressViewStyle(.linear)
                .frame(minWidth: 80)
            Text(job.status == .queued ? "Queued" : "\(Int(job.fractionCompleted * 100))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
            if let onCancel {
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Cancel download")
            }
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
        HStack(alignment: .top, spacing: Theme.Spacing.sm) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(message).font(.callout).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.secondary)
            }
        }
        .padding(Theme.Spacing.md)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous).fill(color.opacity(0.1)))
    }
}

/// Round play/pause control.
struct PlayPauseButton: View {
    let isPlaying: Bool
    var size: CGFloat = 36
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.accentColor))
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .help(isPlaying ? "Pause" : "Play")
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
    }
}
