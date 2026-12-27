import SwiftUI

// MARK: - Empty input: record or drop

/// Two compact panes side by side when there's no input yet: record from the microphone, or drop /
/// choose an audio file, with a hairline between them. While a file is being prepared, recording is
/// unavailable.
struct TranscribeInputChooser: View {
    let isPreparing: Bool
    let isDropTargeted: Bool
    let onRecord: () -> Void
    let onOpen: () -> Void

    private static let iconSize: CGFloat = 34

    var body: some View {
        HStack(spacing: 0) {
            recordPanel
            Hairline(axis: .vertical)
            dropPanel
        }
    }

    private var recordPanel: some View {
        VStack(spacing: Theme.Spacing.sm) {
            RecordButton(isRecording: false, size: Self.iconSize, action: onRecord)
                .disabled(isPreparing)
            VStack(spacing: 1) {
                Text("Record").font(Theme.Dense.uiMedium).foregroundStyle(Theme.Surface.textPrimary)
                Text("Speak into your microphone")
                    .font(Theme.Dense.small).foregroundStyle(Theme.Surface.textSecondary)
            }
            ShortcutHint(keys: "⌘R")
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Theme.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Surface.canvas)
        .opacity(isPreparing ? 0.5 : 1)
        .help(isPreparing ? "Wait for the audio file to finish opening" : "Record from your microphone")
    }

    private var dropPanel: some View {
        VStack(spacing: Theme.Spacing.sm) {
            if isPreparing {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: Self.iconSize)
                VStack(spacing: 1) {
                    Text("Opening audio…").font(Theme.Dense.uiMedium).foregroundStyle(Theme.Surface.textPrimary)
                    Text("Getting it ready to transcribe")
                        .font(Theme.Dense.small).foregroundStyle(Theme.Surface.textSecondary)
                }
            } else {
                Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "waveform.badge.plus")
                    .font(.system(size: 22, weight: .light))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isDropTargeted ? Color.accentColor : Theme.Surface.textSecondary)
                    .frame(height: Self.iconSize)
                    .contentTransition(.symbolEffect(.replace))
                VStack(spacing: 1) {
                    Text(isDropTargeted ? "Release to add" : "Drop an audio file")
                        .font(Theme.Dense.uiMedium).foregroundStyle(Theme.Surface.textPrimary)
                    Text(TranscribeAudioConverter.supportedSummary)
                        .font(Theme.Dense.small).foregroundStyle(Theme.Surface.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Button("Choose File…", action: onOpen)
                    .buttonStyle(.compact)
                    .help("Open an audio file (⌘O)")
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Theme.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isDropTargeted ? Color.accentColor.opacity(0.08) : Theme.Surface.canvas)
        .overlay {
            if isDropTargeted {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 1).allowsHitTesting(false)
            }
        }
        .animation(Theme.Animation.quick, value: isDropTargeted)
    }
}

// MARK: - Recording in progress

struct RecordingPanel: View {
    @ObservedObject var recorder: AudioRecorder
    let onStop: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
            HStack(spacing: Theme.Spacing.sm) {
                Circle().fill(Theme.Colors.danger).frame(width: 7, height: 7)
                    .modifier(BlinkModifier())
                Text("Recording")
                    .font(Theme.Dense.uiMedium)
                    .foregroundStyle(Theme.Colors.danger)
                Spacer()
                Text(Self.timer(recorder.elapsed))
                    .font(.system(size: 17, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.Surface.textPrimary)
                    .contentTransition(.numericText())
                    .accessibilityLabel("Elapsed \(Format.duration(recorder.elapsed))")
            }

            LiveLevelView(levels: paddedLevels, color: Theme.Colors.danger)
                .frame(height: 30)
                .accessibilityHidden(true)

            HStack(spacing: Theme.Spacing.md) {
                Button("Discard", role: .destructive, action: onCancel)
                    .buttonStyle(.compactDestructive)
                    .keyboardShortcut(.escape, modifiers: [])
                    .help("Stop and discard the recording (Esc)")
                Spacer()
                RecordButton(isRecording: true, size: 30, level: recorder.level, action: onStop)
                Spacer()
                ShortcutHint(keys: "⌘R to stop")
                    .frame(minWidth: 70, alignment: .trailing)
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Colors.danger.opacity(0.04))
        .background(Theme.Surface.canvas)
    }

    /// Right-align live levels so the waveform scrolls in from the right.
    private var paddedLevels: [Float] {
        let target = 80
        let levels = recorder.levelHistory
        return levels.count >= target ? levels : Array(repeating: 0.02, count: target - levels.count) + levels
    }

    static func timer(_ t: TimeInterval) -> String {
        let tenths = Int((t * 10).rounded(.down))
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }
}

// MARK: - Loaded input

struct InputAudioCard: View {
    let input: TranscribeSession.Input
    let samples: [Float]
    let isBusy: Bool
    let onReplace: () -> Void
    let onRecordAgain: () -> Void
    let onClear: () -> Void
    @EnvironmentObject private var player: AudioPlayer

    private var isCurrent: Bool { player.isCurrent(input.url) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: input.kind == .recording ? "mic.fill" : "doc.richtext")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                Text(input.displayName)
                    .font(Theme.Dense.uiMedium)
                    .foregroundStyle(Theme.Surface.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(input.displayName)
                Text(subtitle)
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.sm)
                Menu {
                    Button("Choose Another File…", systemImage: "folder", action: onReplace)
                    Button("Record Again", systemImage: "mic", action: onRecordAgain)
                    Divider()
                    Button("Remove", systemImage: "trash", role: .destructive, action: onClear)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(isBusy)
                .help("Replace or remove this audio")
                .accessibilityLabel("Audio actions")
            }

            HStack(spacing: Theme.Spacing.md) {
                PlayPauseButton(isPlaying: isCurrent && player.isPlaying, size: 26) {
                    player.toggle(input.url)
                }
                // Only the waveform and time redraw as playback moves.
                PlaybackPositionReader(clock: player.clock) { time in
                    WaveformView(samples: samples,
                                 progress: isCurrent && total > 0 ? time / total : 0,
                                 activeColor: Color.accentColor,
                                 barWidth: 2, spacing: 1.5) { fraction in
                        if !isCurrent { player.load(input.url) }
                        player.seek(toProgress: fraction)
                    }
                    .frame(height: 40)
                    Text("\(Format.duration(isCurrent ? time : 0)) / \(Format.duration(total))")
                        .font(Theme.Dense.digits)
                        .foregroundStyle(Theme.Surface.textSecondary)
                        .frame(minWidth: 72, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Surface.canvas)
    }

    private var subtitle: String {
        var parts: [String] = [input.kind == .recording ? "Microphone" : "Audio file"]
        if let d = input.duration { parts.append(Format.duration(d)) }
        return parts.joined(separator: " · ")
    }

    private var total: TimeInterval { isCurrent && player.duration > 0 ? player.duration : (input.duration ?? 0) }
}

// MARK: - Small pieces

/// Big circular record / stop button. While recording, a halo pulses with the input level.
struct RecordButton: View {
    let isRecording: Bool
    var size: CGFloat = 72
    var level: Float = 0
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            ZStack {
                if isRecording {
                    Circle()
                        .fill(Theme.Colors.danger.opacity(0.18))
                        .frame(width: size, height: size)
                        .scaleEffect(1 + CGFloat(level) * 0.45)
                        .animation(.easeOut(duration: 0.12), value: level)
                }
                Circle()
                    .fill(Theme.Colors.danger.gradient)
                    .frame(width: size, height: size)
                    .shadow(color: Theme.Colors.danger.opacity(hovering && isEnabled ? 0.3 : 0), radius: hovering && isEnabled ? 5 : 0, y: 1)
                Group {
                    if isRecording {
                        RoundedRectangle(cornerRadius: size * 0.08, style: .continuous)
                            .fill(.white)
                            .frame(width: size * 0.32, height: size * 0.32)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: size * 0.36, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .transition(.scale.combined(with: .opacity))
            }
            .scaleEffect(hovering && isEnabled ? 1.04 : 1)
            .animation(Theme.Animation.quick, value: hovering)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(isRecording ? "Stop recording (⌘R)" : "Start recording (⌘R)")
        .accessibilityLabel(isRecording ? "Stop recording" : "Start recording")
    }
}

struct ShortcutHint: View {
    let keys: String
    var body: some View {
        Text(keys)
            .font(Theme.Dense.small)
            .foregroundStyle(Theme.Surface.textTertiary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous).fill(Theme.Surface.selection.opacity(0.6)))
    }
}

private struct BlinkModifier: ViewModifier {
    @State private var on = false
    func body(content: Content) -> some View {
        content
            .opacity(on ? 0.25 : 1)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { on = true }
            }
    }
}
