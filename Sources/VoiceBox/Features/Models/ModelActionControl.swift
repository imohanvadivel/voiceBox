import SwiftUI

// MARK: - Default-model helpers

extension AppState {
    /// Whether `model` is the selected default for its task.
    func isTaskDefault(_ model: ModelInfo) -> Bool {
        switch model.task {
        case .tts: return selectedTTSModelID == model.id
        case .stt: return selectedSTTModelID == model.id
        }
    }

    /// Makes `model` the default for its task (used by Speak / Transcribe).
    func makeTaskDefault(_ model: ModelInfo) {
        switch model.task {
        case .tts: selectedTTSModelID = model.id
        case .stt: selectedSTTModelID = model.id
        }
    }
}

// MARK: - Action control

/// The trailing control for a model: Get → progress + cancel → Installed / Default.
struct ModelActionControl: View {
    enum Context { case card, row }

    @EnvironmentObject private var app: AppState
    let model: ModelInfo
    var context: Context = .row

    @State private var isRequesting = false

    private var installed: Bool { app.isInstalled(model.id) }
    private var activeJob: DownloadJob? { app.isDownloading(model.id) }
    private var failedJob: DownloadJob? {
        guard let job = app.latestJob(for: model.id), job.status == .failed else { return nil }
        return job
    }

    private enum Phase: Equatable { case installed, downloading, unsupported, available }

    private var phase: Phase {
        if installed { return .installed }
        if activeJob != nil { return .downloading }
        if !model.supported { return .unsupported }
        return .available
    }

    var body: some View {
        Group {
            switch phase {
            case .installed:
                installedView
            case .downloading:
                if let job = activeJob {
                    ModelDownloadIndicator(job: job, width: context == .card ? 140 : 150) {
                        app.cancelDownload(job)
                    }
                }
            case .unsupported:
                ModelBadge("Unsupported", systemImage: "nosign", style: .warning)
                    .help(model.unsupportedReason ?? "This model can't run in VoiceBox yet.")
            case .available:
                getButton
            }
        }
        .animation(Theme.Animation.standard, value: phase)
        .onChange(of: activeJob?.id) { isRequesting = false }
        .onChange(of: installed) { isRequesting = false }
        .onChange(of: app.lastError) { isRequesting = false }
    }

    @ViewBuilder
    private var installedView: some View {
        switch context {
        case .row:
            ModelBadge("Installed", systemImage: "checkmark.circle.fill", style: .success)
        case .card:
            if app.isTaskDefault(model) {
                ModelBadge("Default", systemImage: "checkmark.circle.fill", style: .success)
                    .help("Used by default for \(model.task.displayName.lowercased())")
            } else if model.supported {
                HStack(spacing: Theme.Spacing.sm) {
                    Label("Installed", systemImage: "checkmark")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Button("Use") { app.makeTaskDefault(model) }
                        .buttonStyle(ModelGetButtonStyle())
                        .help("Make \(model.name) the default \(model.task.shortName) model")
                }
            } else {
                ModelBadge("Installed", systemImage: "checkmark.circle.fill", style: .success)
            }
        }
    }

    private var getButton: some View {
        HStack(spacing: Theme.Spacing.xs + 2) {
            if let failedJob {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.Colors.warning)
                    .imageScale(.small)
                    .help("Last download failed: \(failedJob.error ?? "unknown error")")
            }
            Button {
                isRequesting = true
                app.download(model)
            } label: {
                ZStack {
                    Text(failedJob != nil ? "Retry" : "Get").opacity(isRequesting ? 0 : 1)
                    if isRequesting { ProgressView().controlSize(.mini) }
                }
            }
            .buttonStyle(ModelGetButtonStyle())
            .disabled(isRequesting || !app.isBackendReady)
            .help(downloadHelp)
            .accessibilityLabel("Download \(model.name)")
        }
    }

    private var downloadHelp: String {
        if let size = model.sizeBytes { return "Download \(model.name) (\(Format.bytes(size)))" }
        return "Download \(model.name)"
    }
}

// MARK: - Download indicator

/// Compact progress bar with percentage, bytes and a cancel button.
struct ModelDownloadIndicator: View {
    let job: DownloadJob
    var width: CGFloat = 150
    let onCancel: () -> Void

    private var isPreparing: Bool { job.status == .queued || (job.totalBytes ?? 0) <= 0 }

    private var detail: String {
        if isPreparing { return job.status == .queued ? "Waiting…" : "Preparing…" }
        let pct = Int((job.fractionCompleted * 100).rounded(.down))
        return "\(pct)% · \(Format.bytes(job.downloadedBytes ?? 0)) of \(Format.bytes(job.totalBytes))"
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: isPreparing ? nil : job.fractionCompleted)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .animation(.linear(duration: 0.45), value: job.fractionCompleted)
                Text(detail)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.numericText())
            }
            .frame(width: width)
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Cancel download")
            .accessibilityLabel("Cancel download")
        }
        .accessibilityElement(children: .contain)
        .accessibilityValue(detail)
    }
}

// MARK: - Button style

/// App Store-like tinted capsule ("Get", "Use", "Retry").
struct ModelGetButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(.callout, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 12)
            .frame(minWidth: 54, minHeight: 24)
            .background(Capsule().fill(Color.accentColor.opacity(configuration.isPressed ? 0.24 : 0.13)))
            .opacity(isEnabled ? 1 : 0.55)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(Theme.Animation.quick, value: configuration.isPressed)
            .contentShape(Capsule())
    }
}
