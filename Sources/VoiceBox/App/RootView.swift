import AppKit
import SwiftUI

/// Editor-style shell, top to bottom: a 38pt title bar unified with the window frame (traffic
/// lights, "VoiceBox", the task tabs, the Downloads button), a service notice when the service
/// isn't running, the full-bleed task content on the canvas, and a 24pt status bar.
///
/// Before the workspace: the service setup, then once the starter-models screen (Kokoro and
/// Whisper Tiny), unless the user already has a model for each task.
struct RootView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var titleBar = TitleBarMetrics()
    @AppStorage(SettingsKey.starterModelsSeen) private var starterModelsSeen = false
    /// Decided once the installed models are known, so finishing a download doesn't hide the screen.
    private enum StarterDecision { case waiting, show, finished }
    @State private var starters: StarterDecision = .waiting

    var body: some View {
        VStack(spacing: 0) {
            TitleBar(metrics: titleBar, showsWorkspaceControls: screen == .workspace)
            Hairline()
            ZStack {
                switch screen {
                case .setup: SetupView()
                case .starters:
                    StarterModelsView {
                        if app.installedTTSModels.isEmpty && app.pendingLoadModelIDs[.tts] == nil,
                           !app.installedSTTModels.isEmpty || app.pendingLoadModelIDs[.stt] != nil {
                            app.selectedTask = .stt
                        }
                        starterModelsSeen = true
                        starters = .finished
                    }
                case .workspace:
                    VStack(spacing: 0) {
                        ServiceNoticeBar()
                        WorkspaceContent()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        StatusBar()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.Surface.canvas, ignoresSafeAreaEdges: [])
        }
        .animation(reduceMotion ? nil : Theme.Animation.swap, value: screen)
        .ignoresSafeArea(.container, edges: .top)
        .modifier(HiddenToolbarBackground())
        .background(Theme.Surface.chrome)
        .background(WindowChromeConfigurator(metrics: $titleBar))
        .foregroundStyle(Theme.Surface.textPrimary)
        .frame(width: Theme.Layout.windowSize.width, height: Theme.Layout.windowSize.height)
        .onChange(of: app.isBackendReady && app.hasLoadedInstalledModels, initial: true) { decideStarterModels() }
        .sheet(item: Binding(get: { app.modelBrowserTask.map(BrowserRequest.init) },
                             set: { app.modelBrowserTask = $0?.task })) { request in
            ModelBrowserSheet(task: request.task)
                .environmentObject(app)
        }
        .alert("Something went wrong",
               isPresented: Binding(get: { app.lastError != nil }, set: { if !$0 { app.lastError = nil } }),
               presenting: app.lastError) { _ in
            Button("OK", role: .cancel) { app.lastError = nil }
        } message: { message in
            Text(message)
        }
    }

    private struct BrowserRequest: Identifiable {
        let task: ModelTask
        var id: String { task.rawValue }
    }

    private func decideStarterModels() {
        guard !starterModelsSeen, starters == .waiting, app.isBackendReady, app.hasLoadedInstalledModels else { return }
        if StarterModelsView.hasModelsForBothTasks(app) {
            starters = .finished
            starterModelsSeen = true
        } else {
            starters = .show
        }
    }

    private enum Screen { case setup, starters, workspace }

    private var screen: Screen {
        // Use the service state directly here. AppState mirrors it a run-loop turn later.
        switch backend.status {
        case .notInstalled, .installing: return .setup
        case .failed where !backend.isInstalled: return .setup
        case .starting, .ready:
            // Keep the installer visible until the model list decides the next step.
            if starters == .waiting && !starterModelsSeen && !backend.setupLog.isEmpty && !app.initialModelCheckFailed {
                return .setup
            }
        default: break
        }
        return starters == .show ? .starters : .workspace
    }
}

// MARK: - Title bar

/// macOS 15+ (and 26's glass toolbar) paint the empty toolbar's background over the title-bar
/// row drawn below it, hiding the task tabs; keep the toolbar transparent so the row shows.
private struct HiddenToolbarBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}

/// `[traffic lights] VoiceBox  Text to Speech | Speech to Text  ……  [↓]`
private struct TitleBar: View {
    @EnvironmentObject private var app: AppState
    let metrics: TitleBarMetrics
    let showsWorkspaceControls: Bool

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            Text("VoiceBox")
                .font(Theme.Dense.title)
                .foregroundStyle(Theme.Surface.textPrimary)
                .allowsHitTesting(false)
            if showsWorkspaceControls {
                TaskTabs(selection: $app.selectedTask,
                         items: WorkspaceTask.allCases.map { (value: $0, title: $0.title) })
                    .help("Switch task (⌘1 / ⌘2)")
                Spacer(minLength: Theme.Spacing.md)
                DownloadsButton()
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, metrics.leadingInset)
        .padding(.trailing, Theme.Spacing.sm)
        .frame(height: metrics.height)
        .frame(maxWidth: .infinity)
        .background(WindowDragArea())
        .background(Theme.Surface.chrome)
    }
}

// MARK: - Content

private struct WorkspaceContent: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            switch app.selectedTask {
            case .tts: SpeakView()
            case .stt: TranscribeView()
            }
        }
        .animation(reduceMotion ? nil : Theme.Animation.quick, value: app.selectedTask)
        .background {
            // Clicking empty space ends text editing so Space controls playback.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
        }
    }
}

/// Slim full-width notice under the title bar while the service is stopped or failed.
private struct ServiceNoticeBar: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager

    var body: some View {
        if let notice {
            VStack(spacing: 0) {
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: notice.symbol).foregroundStyle(notice.color)
                    Text(notice.message)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(Theme.Surface.textPrimary)
                        .help(notice.message)
                    Spacer(minLength: Theme.Spacing.sm)
                    if let title = notice.actionTitle {
                        Button(title, action: notice.action)
                            .buttonStyle(.compact)
                            .controlSize(.small)
                    }
                }
                .font(Theme.Dense.ui)
                .padding(.horizontal, Theme.Spacing.md)
                .frame(height: 28)
                .background(notice.color.opacity(0.08), ignoresSafeAreaEdges: [])
                Hairline()
            }
            .transition(.opacity)
        }
    }

    private struct Notice {
        let message: String
        let symbol: String
        let color: Color
        var actionTitle: String?
        var action: () -> Void = {}
    }

    private var notice: Notice? {
        switch app.backendStatus {
        case .starting:
            // Startup is already shown in the persistent status bar.
            return nil
        case .stopped:
            return Notice(message: "The local LLM service is stopped.", symbol: "pause.circle.fill",
                          color: Theme.Colors.warning, actionTitle: "Start") { backend.startIfNeeded() }
        case .failed(let message):
            let first = message.components(separatedBy: "\n").first ?? message
            return Notice(message: "The local LLM service couldn't start: \(first)", symbol: "xmark.octagon.fill",
                          color: Theme.Colors.danger, actionTitle: "Retry") { Task { await backend.restart() } }
        case .ready, .notInstalled, .installing:
            return nil
        }
    }
}

// MARK: - Status bar

/// 24pt bar on the chrome color: the service menu on the left; the loaded model, its memory and
/// keyboard hints on the right.
private struct StatusBar: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager
    @EnvironmentObject private var player: AudioPlayer
    @State private var memory: Int64?

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            serviceMenu
            Spacer(minLength: Theme.Spacing.md)
            modelInfo
            ForEach(hints, id: \.self) { hint in
                Text(hint)
                    .foregroundStyle(Theme.Surface.textTertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .font(Theme.Dense.small)
        .padding(.horizontal, Theme.Spacing.sm)
        .frame(height: Theme.Dense.statusBarHeight)
        .frame(maxWidth: .infinity)
        .background(Theme.Surface.chrome, ignoresSafeAreaEdges: [])
        .onChange(of: app.loadedModelIDs, initial: true) { refreshMemory() }
        .onChange(of: app.loadingModelIDs) { refreshMemory() }
        .onChange(of: app.backendStatus) { refreshMemory() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshMemory()
        }
    }

    // MARK: Service

    private var serviceMenu: some View {
        Menu {
            serviceMenuItems
        } label: {
            HStack(spacing: 5) {
                StatusPill(status: app.backendStatus, compact: true)
                    .scaleEffect(0.8)
                Text("Local LLM service · \(statusText)")
            }
            .font(Theme.Dense.small)
            .foregroundStyle(Theme.Surface.textSecondary)
            .padding(.horizontal, 5)
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(ToolbarIconButtonStyle(size: 20))
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Start, stop or restart the local LLM service")
        .accessibilityLabel("Local LLM service, \(statusText)")
    }

    @ViewBuilder
    private var serviceMenuItems: some View {
        switch app.backendStatus {
        case .ready:
            Button("Restart") { Task { await backend.restart() } }
            Button("Stop") { Task { await backend.stop() } }
        case .stopped:
            Button("Start") { backend.startIfNeeded() }
                .disabled(!backend.isInstalled)
        case .failed:
            Button("Retry") { Task { await backend.restart() } }
                .disabled(!backend.isInstalled)
        case .starting, .installing, .notInstalled:
            Button("Stop") { Task { await backend.stop() } }
                .disabled(true)
        }
        Divider()
        Button("Show Log") { NSWorkspace.shared.open(backend.logFileURL) }
    }

    private var statusText: String {
        switch app.backendStatus {
        case .ready: return backend.health?.device?.uppercased() ?? "Running"
        case .starting: return "Starting…"
        case .stopped: return "Stopped"
        case .failed: return "Couldn't start"
        case .installing: return "Installing…"
        case .notInstalled: return "Not installed"
        }
    }

    // MARK: Model info

    private var task: ModelTask { app.selectedTask.modelTask }

    @ViewBuilder
    private var modelInfo: some View {
        let id = app.selectedModelID(for: task)
        let name = app.model(id: id)?.name ?? id
        HStack(spacing: 6) {
            if app.isLoadingModel(id) {
                Text("Loading \(name)…").foregroundStyle(Theme.Surface.textSecondary)
            } else if app.isLoaded(id) {
                Image(systemName: task == .tts ? "waveform" : "text.bubble")
                    .foregroundStyle(Theme.Surface.textTertiary)
                Text(name).foregroundStyle(Theme.Surface.textSecondary)
            } else if app.isBackendReady {
                Text(task == .tts ? "No speech model loaded" : "No transcription model loaded")
                    .foregroundStyle(Theme.Surface.textTertiary)
            }
            if let memory, app.isBackendReady {
                // Labelled, since it covers every loaded model, not just this task's.
                Text("RAM \(Format.bytes(memory))")
                    .font(Theme.Dense.digits)
                    .foregroundStyle(Theme.Surface.textTertiary)
                    .help("Memory used by the local LLM service, including every loaded model")
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
    }

    private var hints: [String] {
        let play = player.hasAudio ? [player.isPlaying ? "Space Pause" : "Space Play"] : []
        switch app.selectedTask {
        case .tts: return play
        case .stt: return play + ["⌘R Record"]
        }
    }

    /// One read of the service's footprint per model-state change (no polling).
    private func refreshMemory() {
        guard app.isBackendReady else { memory = nil; return }
        Task.detached(priority: .utility) {
            let value = ServiceMemory.footprint()
            await MainActor.run { memory = value }
        }
    }
}
