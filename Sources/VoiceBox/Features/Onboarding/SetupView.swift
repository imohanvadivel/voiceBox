import AppKit
import SwiftUI

/// First-run experience: installs the local LLM service. The starter-models screen
/// (`StarterModelsView`) follows once the service is running.
struct SetupView: View {
    @EnvironmentObject private var backend: BackendManager

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showConsole = false

    var body: some View {
        OnboardingLayout {
            VStack(spacing: Theme.Spacing.xl) {
                OnboardingHeader(title: heroTitle, message: heroMessage)
                ZStack(alignment: .top) {
                    switch stage {
                    case .welcome: welcomeContent
                    case .installing: installingContent
                    case .failed(let message): failedContent(message)
                    }
                }
            }
            .animation(reduceMotion ? nil : Theme.Animation.swap, value: stage)
        } below: {
            // Details expand below the installer without moving its controls.
            if showConsole && stage != .welcome {
                SetupConsole(lines: backend.setupLog)
                    .overlay(alignment: .topTrailing) { copyLogButton.padding(Theme.Spacing.xs) }
                    .transition(.opacity)
            }
        }
        .font(Theme.Dense.ui)
        .controlSize(.small)
        .onChange(of: stage) { _, newStage in
            if case .failed = newStage { withAnimation(reduceMotion ? nil : Self.consoleAnimation) { showConsole = !isCancelled } }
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
        case .installing, .starting, .ready: return .installing
        case .failed(let message): return .failed(message)
        default: return .welcome
        }
    }

    // MARK: - Hero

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
            return "Turn text into speech or transcribe audio, right on your Mac."
        case .installing:
            return "You can keep using your Mac while setup finishes."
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
        VStack(spacing: Theme.Spacing.xl) {
            DensePanel(padding: Theme.Spacing.lg) {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    FactRow(symbol: "arrow.down.circle", title: "One-time setup · About 1 GB",
                            detail: "Install the speech engine, then choose which models to add.")
                    Hairline()
                    FactRow(symbol: "lock.shield", title: "Works offline",
                            detail: "Your audio and text stay on this Mac. No account needed.")
                }
            }

            VStack(spacing: Theme.Spacing.sm) {
                Button(FileManager.default.fileExists(atPath: AppPaths.incompleteSetup.path) ? "Resume Setup" : "Set Up VoiceBox",
                       action: startSetup)
                    .buttonStyle(.compactProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                Text("Setup takes a few minutes and needs an internet connection.")
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Surface.textSecondary)
            }
        }
    }

    // MARK: - Installing

    private var installingContent: some View {
        let phase = currentPhase
        return VStack(spacing: Theme.Spacing.xl) {
            DensePanel(padding: Theme.Spacing.lg) {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    ProgressView(value: progressFraction(phase))
                        .progressViewStyle(.linear)
                        .animation(reduceMotion ? nil : Theme.Animation.swap, value: phase)
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm + 2) {
                        ForEach(SetupPhase.allCases) { row in
                            PhaseRow(phase: row, state: row < phase ? .done : row == phase ? .active : .pending)
                        }
                    }
                    Group {
                        let line = currentLine ?? "Preparing…"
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
                if backend.canCancelSetup {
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
            withAnimation(reduceMotion ? nil : Self.consoleAnimation) { showConsole.toggle() }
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

    /// Highest phase reached in the current installation attempt.
    private var currentPhase: SetupPhase {
        if backend.status == .starting || backend.status == .ready { return .startEngine }
        var reached = SetupPhase.prepare
        for line in backend.setupLog {
            if line == "==> Repairing incomplete environment" { reached = .prepare }
            if let phase = SetupPhase.phase(forLine: line), phase > reached { reached = phase }
        }
        return reached
    }

    private func progressFraction(_ currentPhase: SetupPhase) -> Double {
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
        withAnimation(reduceMotion ? nil : Theme.Animation.standard) { showConsole = false }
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
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(Theme.Dense.ui).foregroundStyle(Theme.Surface.textSecondary)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct PhaseRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        .animation(reduceMotion ? nil : Theme.Animation.standard, value: state)
        .accessibilityElement(children: .combine)
        .accessibilityValue(state == .done ? "Done" : state == .active ? "In progress" : "Pending")
    }
}

/// Auto-scrolling monospaced log view.
private struct SetupConsole: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        if animated && !reduceMotion {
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
