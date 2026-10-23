import SwiftUI

// MARK: - Empty input: record or drop

/// Two side-by-side choices shown when there's no input yet: a big record button and a file drop zone.
struct TranscribeInputChooser: View {
    let isPreparing: Bool
    let isDropTargeted: Bool
    let onRecord: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.lg) {
            recordPanel
            dropPanel
        }
        .frame(height: 220)
    }

    private var recordPanel: some View {
        VStack(spacing: Theme.Spacing.md) {
            Spacer(minLength: 0)
            RecordButton(isRecording: false, size: 76, action: onRecord)
            VStack(spacing: 2) {
                Text("Record").font(Theme.Typography.headline)
                Text("Speak into your microphone")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            ShortcutHint(keys: "⌘R")
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(panelBackground(highlighted: false))
    }

    private var dropPanel: some View {
        VStack(spacing: Theme.Spacing.md) {
            Spacer(minLength: 0)
            if isPreparing {
                ProgressView().controlSize(.large)
                    .frame(height: 76)
                Text("Preparing audio…").font(Theme.Typography.headline)
                Text("Converting to 16 kHz mono").font(.callout).foregroundStyle(.secondary)
            } else {
                Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "waveform.badge.plus")
                    .font(.system(size: 40, weight: .light))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                    .frame(height: 76)
                    .contentTransition(.symbolEffect(.replace))
                VStack(spacing: 2) {
                    Text(isDropTargeted ? "Release to add" : "Drop an audio file")
                        .font(Theme.Typography.headline)
                    Text(TranscribeAudioConverter.supportedSummary)
                        .font(.callout).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                Button("Choose File…", action: onOpen)
                    .buttonStyle(.secondary)
                    .help("Open an audio file (⌘O)")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(panelBackground(highlighted: isDropTargeted, dashed: true))
        .animation(Theme.Animation.quick, value: isDropTargeted)
    }

    private func panelBackground(highlighted: Bool, dashed: Bool = false) -> some View {
        RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
            .fill(highlighted ? Color.accentColor.opacity(0.08) : Color.clear)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .fill(.background.secondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(highlighted ? Color.accentColor : Theme.Colors.subtleStroke,
                                  style: StrokeStyle(lineWidth: highlighted ? 2 : 1, dash: dashed && !highlighted ? [6, 4] : []))
            )
    }
}

// MARK: - Recording in progress

struct RecordingPanel: View {
    @ObservedObject var recorder: AudioRecorder
    let onStop: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.lg) {
            HStack(spacing: Theme.Spacing.sm) {
                Circle().fill(Theme.Colors.danger).frame(width: 8, height: 8)
                    .modifier(BlinkModifier())
                Text("Recording")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.Colors.danger)
                Spacer()
                Text(Self.timer(recorder.elapsed))
                    .font(.system(size: 28, weight: .medium, design: .rounded).monospacedDigit())
                    .contentTransition(.numericText())
                    .accessibilityLabel("Elapsed \(Format.duration(recorder.elapsed))")
            }

            LiveLevelView(levels: paddedLevels, color: Theme.Colors.danger)
                .frame(height: 64)
                .accessibilityHidden(true)

            HStack(spacing: Theme.Spacing.lg) {
                Button("Discard", role: .destructive, action: onCancel)
                    .buttonStyle(.secondary)
                    .keyboardShortcut(.escape, modifiers: [])
                    .help("Stop and discard the recording (Esc)")
                Spacer()
                RecordButton(isRecording: true, size: 64, level: recorder.level, action: onStop)
                Spacer()
                ShortcutHint(keys: "⌘R to stop")
                    .frame(minWidth: 80, alignment: .trailing)
            }
        }
        .padding(Theme.Spacing.xl)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 220)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .fill(.background.secondary)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Colors.danger.opacity(0.35))
        )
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
        Card(padding: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: input.kind == .recording ? "mic.fill" : "doc.richtext")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.Colors.stt)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Theme.Colors.stt.opacity(0.12)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(input.displayName)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1).truncationMode(.middle)
                            .help(input.displayName)
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: Theme.Spacing.sm)
                    Menu {
                        Button("Choose Another File…", systemImage: "folder", action: onReplace)
                        Button("Record Again", systemImage: "mic", action: onRecordAgain)
                        Divider()
                        Button("Remove", systemImage: "trash", role: .destructive, action: onClear)
                    } label: {
                        Image(systemName: "ellipsis.circle").imageScale(.large)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(isBusy)
                    .help("Replace or remove this audio")
                }

                HStack(spacing: Theme.Spacing.md) {
                    PlayPauseButton(isPlaying: isCurrent && player.isPlaying, size: 32) {
                        player.toggle(input.url)
                    }
                    WaveformView(samples: samples,
                                 progress: isCurrent ? player.progress : 0,
                                 activeColor: Theme.Colors.stt,
                                 barWidth: 2.5, spacing: 1.5) { fraction in
                        if !isCurrent { player.load(input.url) }
                        player.seek(toProgress: fraction)
                    }
                    .frame(height: 36)
                    Text(timeLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 72, alignment: .trailing)
                }
            }
        }
    }

    private var subtitle: String {
        var parts: [String] = [input.kind == .recording ? "Microphone" : "Audio file"]
        if let d = input.duration { parts.append(Format.duration(d)) }
        return parts.joined(separator: " · ")
    }

    private var timeLabel: String {
        let total = isCurrent && player.duration > 0 ? player.duration : (input.duration ?? 0)
        let current = isCurrent ? player.currentTime : 0
        return "\(Format.duration(current)) / \(Format.duration(total))"
    }
}

// MARK: - Small pieces

/// Big circular record / stop button. While recording, a halo pulses with the input level.
struct RecordButton: View {
    let isRecording: Bool
    var size: CGFloat = 72
    var level: Float = 0
    let action: () -> Void
    @State private var hovering = false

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
                    .shadow(color: Theme.Colors.danger.opacity(hovering ? 0.45 : 0.25), radius: hovering ? 10 : 6, y: 2)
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
            .scaleEffect(hovering ? 1.04 : 1)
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
            .font(.caption.weight(.medium))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Theme.Colors.subtleFill))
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
