import AppKit
import SwiftUI

/// First-run experience: installs the local LLM service. The starter-models screen
/// (`StarterModelsView`) follows once the service is running.
struct SetupView: View {
    @EnvironmentObject private var backend: BackendManager

    @State private var showConsole = false

    var body: some View {
        OnboardingLayout {
            VStack(spacing: Theme.Spacing.xxl) {
                hero
                switch stage {
                case .welcome: welcomeContent
                case .installing: installingContent
                case .failed(let message): failedContent(message)
                }
            }
            .animation(Theme.Animation.standard, value: stage)
        } below: {
            // Outside the centered block, so opening it doesn't move anything above.
            if showConsole && stage != .welcome {
                SetupConsole(lines: backend.setupLog)
                    .overlay(alignment: .topTrailing) { copyLogButton.padding(Theme.Spacing.xs) }
                    .transition(.opacity)
            }
        }
        .font(Theme.Dense.ui)
        .controlSize(.small)
        .onChange(of: stage) { _, newStage in
            if case .failed = newStage { withAnimation(Self.consoleAnimation) { showConsole = true } }
        }
    }

    private static let consoleAnimation = SwiftUI.Animation.easeOut(duration: 0.18)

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
            Image(systemName: heroSymbol)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.variableColor.iterative, isActive: stage == .installing)
                .contentTransition(.symbolEffect(.replace))
                .frame(height: 34)
                .accessibilityHidden(true)
            // Title and description read as one unit.
            VStack(spacing: Theme.Spacing.xs) {
                Text(heroTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .multilineTextAlignment(.center)
                Text(heroMessage)
                    .font(Theme.Dense.ui)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            return "Natural speech and transcription, running privately on your Mac."
        case .installing:
            return "This takes a few minutes. You can keep using your Mac in the meantime."
        case .failed:
            return isCancelled
                ? "No problem. You can pick up where you left off at any time."
                : "Something went wrong while installing the service. Check your internet connection and try again. Already downloaded packages are reused."
        }
    }

    private var isCancelled: Bool {
        if case .failed(let message) = stage { return message.localizedCaseInsensitiveContains("cancel") }
        return false
    }

    // MARK: - Welcome

    private var welcomeContent: some View {
        VStack(spacing: Theme.Spacing.xxl) {
            DensePanel(padding: Theme.Spacing.lg) {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    FactRow(symbol: "lock.shield", title: "Private by design",
                            detail: "Models run locally. No accounts, no cloud.")
                    FactRow(symbol: "bolt", title: "Fast on Apple silicon",
                            detail: "Uses the Mac's GPU through Metal when available.")
                }
            }

            Button("Set Up VoiceBox", action: startSetup)
                .buttonStyle(.compactProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .help("Install the local LLM service (needs an internet connection)")
        }
    }

    // MARK: - Installing

    private var installingContent: some View {
        VStack(spacing: Theme.Spacing.xl) {
            DensePanel(padding: Theme.Spacing.lg) {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    ProgressView(value: progressFraction)
                        .progressViewStyle(.linear)
                        .animation(Theme.Animation.standard, value: progressFraction)
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm + 2) {
                        ForEach(SetupPhase.allCases) { phase in
                            PhaseRow(phase: phase, state: state(of: phase))
                        }
                    }
                    if let line = currentLine {
                        Text(line)
                            .font(Theme.Dense.mono)
                            .foregroundStyle(Theme.Surface.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(line)
                    }
                }
            }

            HStack {
                detailsToggle
                Spacer()
                if backend.isSettingUp {
                    Button("Cancel Setup", role: .cancel) { backend.cancelSetup() }
                        .buttonStyle(.compact)
                        .help("Stop the installation. You can resume later.")
                }
            }
        }
    }

    // MARK: - Failed

    private func failedContent(_ message: String) -> some View {
        VStack(spacing: Theme.Spacing.xl) {
            InlineBanner(kind: isCancelled ? .info : .error, message: message)

            HStack(spacing: Theme.Spacing.sm) {
                Button(isCancelled ? "Resume Setup" : "Try Again", action: startSetup)
                    .buttonStyle(.compactProminent)
                    .keyboardShortcut(.defaultAction)
                Button("Open Log") { NSWorkspace.shared.open(backend.logFileURL) }
                    .buttonStyle(.compact)
                    .help(backend.logFileURL.path)
            }

            if !backend.setupLog.isEmpty {
                detailsToggle.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Console

    private var detailsToggle: some View {
        Button {
            withAnimation(Self.consoleAnimation) { showConsole.toggle() }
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
        .font(Theme.Dense.ui)
        .help("Show the installer output")
    }

    private var copyLogButton: some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(backend.setupLog.joined(separator: "\n"), forType: .string)
        } label: {
            Image(systemName: "doc.on.doc")
        }
        .buttonStyle(.toolbarIcon)
        .disabled(backend.setupLog.isEmpty)
        .accessibilityLabel("Copy")
        .help("Copy the installer output")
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
        withAnimation(Theme.Animation.standard) { showConsole = false }
        // Unstructured task: keeps running after RootView swaps SetupView out once the service is ready.
        Task { @MainActor [backend] in _ = await backend.runSetup() }
    }
}

// MARK: - Phases

private enum SetupPhase: Int, CaseIterable, Identifiable, Comparable {
    case prepare, python, packages, languageData, verify, startEngine

    var id: Int { rawValue }

    static func < (lhs: SetupPhase, rhs: SetupPhase) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .prepare: return "Preparing installer"
        case .python: return "Preparing the service"
        case .packages: return "Installing machine-learning libraries"
        case .languageData: return "Adding language data"
        case .verify: return "Verifying installation"
        case .startEngine: return "Starting the service"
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
                .font(.system(size: 13))
                .foregroundStyle(Theme.Surface.textSecondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.Dense.uiMedium)
                Text(detail).font(Theme.Dense.small).foregroundStyle(Theme.Surface.textSecondary)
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
                    ProgressView().controlSize(.mini)
                case .pending:
                    Image(systemName: "circle")
                        .foregroundStyle(.quaternary)
                }
            }
            .frame(width: 16, height: 16)

            Text(phase.title)
                .foregroundStyle(state == .pending ? .secondary : .primary)
                .fontWeight(state == .active ? .medium : .regular)
            if state == .active, let subtitle = phase.subtitle {
                Text(subtitle)
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Surface.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .font(Theme.Dense.ui)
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
                            .font(Theme.Dense.mono)
                            .foregroundStyle(style(for: line))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .textSelection(.enabled)
                .padding(Theme.Spacing.sm)
            }
            .frame(height: 200)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .fill(Theme.Surface.field)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .strokeBorder(Theme.Surface.hairline)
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
        if line.hasPrefix("==>") { return Theme.Surface.textPrimary }
        return Theme.Surface.textSecondary
    }
}
