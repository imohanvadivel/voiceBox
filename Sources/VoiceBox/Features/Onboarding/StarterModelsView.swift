import SwiftUI

/// Shown once, after the local LLM service is set up: recommends two small models to try VoiceBox
/// with — Kokoro for speech and Whisper Tiny for transcription. Downloading is the primary action;
/// Skip goes straight to the workspace. Either way it isn't shown again.
///
/// Each model downloads through `AppState.use(_:)`, so it's selected for its task and loaded as
/// soon as it arrives. "Continue" doesn't wait: downloads keep going (the model chip shows them).
struct StarterModelsView: View {
    @EnvironmentObject private var app: AppState
    let onFinish: () -> Void

    @State private var started = false

    struct Starter: Identifiable {
        let id: String
        let name: String
        let purpose: String
        let symbol: String
        /// Used until the service has listed its recommended models.
        let fallbackSize: Int64
    }

    static let starters: [Starter] = [
        Starter(id: AppSettings.defaultTTSModel, name: "Kokoro", purpose: "Text to speech · natural voices in 8 languages",
                symbol: "waveform", fallbackSize: 355_500_000),
        Starter(id: "openai/whisper-tiny", name: "Whisper Tiny", purpose: "Speech to text · fast, many languages",
                symbol: "text.bubble", fallbackSize: 156_000_000),
    ]

    /// True once the user has a model for each task, so there's nothing to recommend.
    static func hasModelsForBothTasks(_ app: AppState) -> Bool {
        !app.installedModels(for: .tts).isEmpty && !app.installedModels(for: .stt).isEmpty
    }

    private var missing: [Starter] { Self.starters.filter { !app.isInstalled($0.id) } }
    private var isDownloading: Bool { Self.starters.contains { app.isDownloading($0.id) != nil } }
    private var allInstalled: Bool { missing.isEmpty }

    private func size(of starter: Starter) -> Int64 {
        app.model(id: starter.id)?.sizeBytes ?? starter.fallbackSize
    }

    var body: some View {
        OnboardingLayout {
            VStack(spacing: Theme.Spacing.xxl) {
                hero
                DensePanel(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(Array(Self.starters.enumerated()), id: \.element.id) { index, starter in
                            if index > 0 { Hairline() }
                            StarterRow(starter: starter, size: size(of: starter)) { download(starter) }
                        }
                    }
                }
                actions
            }
        }
        .font(Theme.Dense.ui)
        .controlSize(.small)
        .animation(Theme.Animation.standard, value: allInstalled)
        .animation(Theme.Animation.standard, value: isDownloading)
    }

    // MARK: Hero

    private var hero: some View {
        VStack(spacing: Theme.Spacing.md) {
            Image(systemName: allInstalled ? "checkmark.circle" : "arrow.down.circle")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.pulse, isActive: isDownloading)
                .contentTransition(.symbolEffect(.replace))
                .frame(height: 34)
                .accessibilityHidden(true)
            // Title and description read as one unit.
            VStack(spacing: Theme.Spacing.xs) {
                Text(allInstalled ? "You're all set" : "Download starter models")
                    .font(.system(size: 17, weight: .semibold))
                    .multilineTextAlignment(.center)
                Text(allInstalled
                     ? "Both models are downloaded. Type something to hear it, or record a note to transcribe."
                     : "Two small models to get you started: one reads text aloud, the other transcribes speech.")
                    .font(Theme.Dense.ui)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        VStack(spacing: Theme.Spacing.md) {
            if allInstalled {
                Button("Start Using VoiceBox", action: onFinish)
                    .buttonStyle(.compactProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            } else if isDownloading || started {
                Button("Continue", action: onFinish)
                    .buttonStyle(.compactProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .help("Start using VoiceBox now. The downloads keep going.")
                Text("Downloads keep going in the background, and each model loads when it's ready.")
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Surface.textTertiary)
                    .multilineTextAlignment(.center)
            } else {
                Button(downloadTitle, action: downloadAll)
                    .buttonStyle(.compactProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!app.isBackendReady)
                Button("Skip for Now", action: onFinish)
                    .buttonStyle(.link)
                    .help("Go to VoiceBox without downloading. You can pick models later from the model menu.")
            }
        }
    }

    private var downloadTitle: String {
        let total = Format.bytes(missing.reduce(0) { $0 + size(of: $1) })
        return missing.count == Self.starters.count ? "Download Both (\(total))" : "Download (\(total))"
    }

    private func downloadAll() {
        started = true
        missing.forEach(download)
    }

    private func download(_ starter: Starter) {
        started = true
        guard !app.isInstalled(starter.id), app.isDownloading(starter.id) == nil else { return }
        if let model = app.model(id: starter.id) {
            app.use(model)
        } else {
            app.download(modelID: starter.id)
        }
    }
}

/// `[symbol] Name / purpose ……… state`, where the state is the size, download progress,
/// "Downloaded", or a failure with Retry.
private struct StarterRow: View {
    @EnvironmentObject private var app: AppState
    let starter: StarterModelsView.Starter
    let size: Int64
    let onRetry: () -> Void

    private var job: DownloadJob? { app.isDownloading(starter.id) }
    private var installed: Bool { app.isInstalled(starter.id) }
    private var failure: DownloadJob? {
        guard !installed, job == nil, let last = app.latestJob(for: starter.id), last.status == .failed else { return nil }
        return last
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: starter.symbol)
                .font(.system(size: 15))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(starter.name).font(Theme.Dense.uiMedium)
                Text(starter.purpose)
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.sm)
            status
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md + 2)
        .animation(Theme.Animation.quick, value: installed)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var status: some View {
        if installed {
            Label("Downloaded", systemImage: "checkmark.circle.fill")
                .font(Theme.Dense.small)
                .foregroundStyle(Theme.Colors.success)
                .transition(.opacity)
        } else if let job {
            HStack(spacing: 6) {
                ProgressView(value: job.status == .queued ? nil : job.fractionCompleted)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .frame(width: 80)
                Text(job.status == .queued ? "Waiting" : "\(Int(job.fractionCompleted * 100))%")
                    .font(Theme.Dense.digits)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .frame(width: 34, alignment: .trailing)
                Button { app.cancelDownload(job) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.toolbarIcon(size: 20))
                    .help("Cancel download")
                    .accessibilityLabel("Cancel download")
            }
        } else if let failure {
            HStack(spacing: Theme.Spacing.sm) {
                Text("Couldn't download")
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Colors.danger)
                    .help(failure.error ?? "The download failed.")
                Button("Retry", action: onRetry)
                    .buttonStyle(.compact)
                    .disabled(!app.isBackendReady)
            }
        } else {
            Text(Format.bytes(size))
                .font(Theme.Dense.digits)
                .foregroundStyle(Theme.Surface.textSecondary)
        }
    }
}
