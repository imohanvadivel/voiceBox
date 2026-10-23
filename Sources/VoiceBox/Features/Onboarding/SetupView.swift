import AppKit
import SwiftUI

/// First-run experience: installs the local Python engine, then (optionally) queues the
/// recommended models so the app is ready to speak as soon as the downloads finish.
struct SetupView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager

    @AppStorage("setup.downloadRecommended") private var downloadRecommended = true
    @State private var showConsole = false

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.xl) {
                hero
                switch stage {
                case .welcome: welcomeContent
                case .installing: installingContent
                case .failed(let message): failedContent(message)
                }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, Theme.Spacing.screen)
            .padding(.vertical, Theme.Spacing.xxl)
            .frame(maxWidth: .infinity)
            .animation(Theme.Animation.standard, value: stage)
        }
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("Welcome")
        .onChange(of: stage) { _, newStage in
            if case .failed = newStage { withAnimation(Theme.Animation.standard) { showConsole = true } }
        }
    }

    // MARK: - Stage

    private enum Stage: Equatable {
        case welcome, installing, failed(String)
    }

    private var stage: Stage {
        if backend.isSettingUp { return .installing }
        switch backend.status {
        case .installing, .starting: return .installing
        case .failed(let message): return .failed(message)
        default: return .welcome
        }
    }

    // MARK: - Hero

    private var hero: some View {
        VStack(spacing: Theme.Spacing.md) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.25), Theme.Colors.stt.opacity(0.18)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 96, height: 96)
                Image(systemName: heroSymbol)
                    .font(.system(size: 42, weight: .medium))
                    .foregroundStyle(LinearGradient(colors: [Color.accentColor, Theme.Colors.stt],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                    .symbolEffect(.variableColor.iterative, isActive: stage == .installing)
                    .contentTransition(.symbolEffect(.replace))
            }
            .accessibilityHidden(true)

            Text(heroTitle)
                .font(Theme.Typography.largeTitle)
                .multilineTextAlignment(.center)
            Text(heroMessage)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var heroSymbol: String {
        switch stage {
        case .welcome: return "waveform"
        case .installing: return "waveform"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private var heroTitle: String {
        switch stage {
        case .welcome: return "Welcome to VoiceBox"
        case .installing: return "Setting up VoiceBox"
        case .failed: return isCancelled ? "Setup was cancelled" : "Setup didn't finish"
        }
    }

    private var heroMessage: String {
        switch stage {
        case .welcome:
            return "VoiceBox turns text into natural speech and transcribes audio entirely on your Mac. "
                + "To do that, it installs a private Python engine with PyTorch and Hugging Face Transformers. "
                + "This is a one-time download of a few gigabytes, and nothing you type or record ever leaves your computer."
        case .installing:
            return "This usually takes a few minutes, depending on your connection. You can keep using your Mac in the meantime."
        case .failed:
            return isCancelled
                ? "No problem. You can pick up where you left off at any time."
                : "Something went wrong while installing the engine. Check your internet connection and try again. Already downloaded packages are reused."
        }
    }

    private var isCancelled: Bool {
        if case .failed(let message) = stage { return message.localizedCaseInsensitiveContains("cancel") }
        return false
    }

    // MARK: - Welcome

    private var welcomeContent: some View {
        VStack(spacing: Theme.Spacing.lg) {
            Card {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    FactRow(symbol: "lock.shield", title: "Private by design",
                            detail: "Models run locally. No accounts, no cloud.")
                    FactRow(symbol: "arrow.down.circle", title: "About 3 GB to download",
                            detail: "Python 3.12 and ML libraries, installed in VoiceBox's own folder.")
                    FactRow(symbol: "bolt", title: "Fast on Apple silicon",
                            detail: "Uses the Mac's GPU through Metal when available.")
                }
            }

            recommendedToggle

            VStack(spacing: Theme.Spacing.sm) {
                PrimaryButton("Set Up VoiceBox", systemImage: "arrow.down.circle.fill", action: startSetup)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .help("Install the local engine (needs an internet connection)")
                Text("You can remove everything later from Settings.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.top, Theme.Spacing.xs)
        }
    }

    private var recommendedToggle: some View {
        Toggle(isOn: $downloadRecommended) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Also download the recommended models")
                    .font(.body.weight(.medium))
                Text(recommendedSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, Theme.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var recommendedSummary: String {
        Self.recommendedModels.map { "\($0.name) for \($0.purpose) (\($0.size))" }.joined(separator: " and ")
    }

    // MARK: - Installing

    private var installingContent: some View {
        VStack(spacing: Theme.Spacing.lg) {
            Card {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    ProgressView(value: progressFraction)
                        .progressViewStyle(.linear)
                        .animation(Theme.Animation.standard, value: progressFraction)
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        ForEach(SetupPhase.allCases) { phase in
                            PhaseRow(phase: phase, state: state(of: phase))
                        }
                    }
                    if let line = currentLine {
                        Text(line)
                            .font(Theme.Typography.mono)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(line)
                    }
                }
            }

            consoleSection

            if backend.isSettingUp {
                Button("Cancel Setup", role: .cancel) { backend.cancelSetup() }
                    .buttonStyle(.secondary)
                    .help("Stop the installation. You can resume later.")
            }
        }
    }

    // MARK: - Failed

    private func failedContent(_ message: String) -> some View {
        VStack(spacing: Theme.Spacing.lg) {
            InlineBanner(kind: isCancelled ? .info : .error, message: message)

            if !isCancelled { recommendedToggle }

            HStack(spacing: Theme.Spacing.sm) {
                PrimaryButton(isCancelled ? "Resume Setup" : "Try Again", systemImage: "arrow.clockwise", action: startSetup)
                    .keyboardShortcut(.defaultAction)
                Button("Open Log") { NSWorkspace.shared.open(backend.logFileURL) }
                    .buttonStyle(.secondary)
                    .help(backend.logFileURL.path)
            }

            if !backend.setupLog.isEmpty { consoleSection }
        }
    }

    // MARK: - Console

    private var consoleSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack {
                Button {
                    withAnimation(Theme.Animation.standard) { showConsole.toggle() }
                } label: {
                    HStack(spacing: Theme.Spacing.xs) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .rotationEffect(.degrees(showConsole ? 90 : 0))
                        Text(showConsole ? "Hide Details" : "Show Details")
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show the installer output")

                Spacer()

                if showConsole && !backend.setupLog.isEmpty {
                    Button {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(backend.setupLog.joined(separator: "\n"), forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy the installer output")
                }
            }
            .font(.callout)

            if showConsole {
                SetupConsole(lines: backend.setupLog)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Progress model

    /// Highest phase reached according to the streamed log.
    private var currentPhase: SetupPhase {
        if case .starting = backend.status, !backend.isSettingUp { return .startEngine }
        var reached = SetupPhase.prepare
        for line in backend.setupLog {
            if let phase = SetupPhase.phase(forLine: line), phase > reached { reached = phase }
        }
        return reached
    }

    private func state(of phase: SetupPhase) -> PhaseRow.State {
        let current = currentPhase
        if phase < current { return .done }
        if phase == current { return .active }
        return .pending
    }

    private var progressFraction: Double {
        let phases = SetupPhase.allCases
        guard let index = phases.firstIndex(of: currentPhase) else { return 0 }
        // Each completed phase counts fully; the active one counts half.
        return min((Double(index) + 0.5) / Double(phases.count), 0.98)
    }

    private var currentLine: String? {
        guard let last = backend.setupLog.last(where: { !$0.isEmpty }) else { return nil }
        return last.hasPrefix("==> ") ? String(last.dropFirst(4)) : last
    }

    // MARK: - Actions

    private func startSetup() {
        let wantsModels = downloadRecommended
        withAnimation(Theme.Animation.standard) { showConsole = false }
        // Unstructured task: keeps running after RootView swaps SetupView out once the engine is ready.
        Task { @MainActor [app, backend] in
            let succeeded = await backend.runSetup()
            guard succeeded, wantsModels else { return }
            // AppState mirrors the backend status asynchronously; give it a moment to catch up.
            for _ in 0..<40 where !app.isBackendReady {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard app.isBackendReady else { return }
            await app.refreshModels()
            for model in Self.recommendedModels where !app.isInstalled(model.id) && app.isDownloading(model.id) == nil {
                app.download(modelID: model.id)
            }
        }
    }

    // MARK: - Recommended models

    struct RecommendedModel {
        let id: String
        let name: String
        let purpose: String
        let size: String
    }

    static let recommendedModels: [RecommendedModel] = [
        RecommendedModel(id: AppSettings.defaultTTSModel, name: "Kokoro", purpose: "speech", size: "~330 MB"),
        RecommendedModel(id: AppSettings.defaultSTTModel, name: "Whisper Small", purpose: "transcription", size: "~970 MB"),
    ]
}

// MARK: - Phases

private enum SetupPhase: Int, CaseIterable, Identifiable, Comparable {
    case prepare, python, packages, languageData, verify, startEngine

    var id: Int { rawValue }

    static func < (lhs: SetupPhase, rhs: SetupPhase) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .prepare: return "Preparing installer"
        case .python: return "Creating Python 3.12 environment"
        case .packages: return "Installing PyTorch & Transformers"
        case .languageData: return "Adding language data"
        case .verify: return "Verifying installation"
        case .startEngine: return "Starting the engine"
        }
    }

    var subtitle: String? {
        switch self {
        case .packages: return "The largest step — a few minutes"
        default: return nil
        }
    }

    /// Maps `setup_env.sh` step markers ("==> …") to phases.
    static func phase(forLine line: String) -> SetupPhase? {
        guard line.hasPrefix("==>") else {
            return line.hasPrefix("Environment ready") ? .startEngine : nil
        }
        let text = line.lowercased()
        if text.contains("setup complete") { return .startEngine }
        if text.contains("verifying") { return .verify }
        if text.contains("language data") || text.contains("en_core_web") { return .languageData }
        if text.contains("installing packages") { return .packages }
        if text.contains("creating python") || text.contains("python:") || text.contains("reusing existing") { return .python }
        if text.contains("uv") { return .prepare }
        return nil
    }
}

// MARK: - Subviews

private struct FactRow: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct PhaseRow: View {
    enum State { case pending, active, done }

    let phase: SetupPhase
    let state: State

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            ZStack {
                switch state {
                case .done:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Theme.Colors.success)
                        .transition(.scale.combined(with: .opacity))
                case .active:
                    ProgressView().controlSize(.small)
                case .pending:
                    Image(systemName: "circle")
                        .foregroundStyle(.quaternary)
                }
            }
            .frame(width: 18, height: 18)

            Text(phase.title)
                .foregroundStyle(state == .pending ? .secondary : .primary)
                .fontWeight(state == .active ? .medium : .regular)
            if state == .active, let subtitle = phase.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .animation(Theme.Animation.standard, value: state)
        .accessibilityElement(children: .combine)
        .accessibilityValue(state == .done ? "Done" : state == .active ? "In progress" : "Pending")
    }
}

/// Auto-scrolling monospaced log view.
private struct SetupConsole: View {
    let lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(Theme.Typography.mono)
                            .foregroundStyle(style(for: line))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .textSelection(.enabled)
                .padding(Theme.Spacing.md)
            }
            .frame(height: 200)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    .strokeBorder(Theme.Colors.subtleStroke)
            )
            .onAppear { scrollToEnd(proxy, animated: false) }
            .onChange(of: lines.count) { scrollToEnd(proxy, animated: true) }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !lines.isEmpty else { return }
        if animated {
            withAnimation(.linear(duration: 0.1)) { proxy.scrollTo(lines.count - 1, anchor: .bottom) }
        } else {
            proxy.scrollTo(lines.count - 1, anchor: .bottom)
        }
    }

    private func style(for line: String) -> Color {
        let lower = line.lowercased()
        if lower.contains("error") || lower.contains("failed") { return Theme.Colors.danger }
        if lower.hasPrefix("==> warning") || lower.hasPrefix("warning") { return Theme.Colors.warning }
        if line.hasPrefix("==>") { return .primary }
        return .secondary
    }
}
