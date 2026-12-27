import AppKit
import SwiftUI

final class VoiceBoxAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Running as a bare SwiftPM executable in development: make it a regular foreground app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Create the Transcribe session now so ⌘R / ⌘O issued before that screen is shown are not lost.
        TranscribeSession.activate()
        installTerminationSignalHandlers()
    }

    private var signalSources: [DispatchSourceSignal] = []

    /// Turn SIGTERM / SIGINT (e.g. `kill`, Ctrl-C in a terminal) into a normal quit so the
    /// backend process is shut down through `willTerminate` instead of being orphaned.
    private func installTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Notifications used by menu commands; feature views subscribe with `.onReceive`.
extension Notification.Name {
    /// ⌘↩ — generate speech / start transcription on the current screen.
    static let voiceBoxPrimaryAction = Notification.Name("VoiceBox.primaryAction")
    /// ⌘R — start/stop microphone recording on the Transcribe screen.
    static let voiceBoxToggleRecording = Notification.Name("VoiceBox.toggleRecording")
    /// ⌘O — open an audio file to transcribe.
    static let voiceBoxOpenAudioFile = Notification.Name("VoiceBox.openAudioFile")
}

@main
struct VoiceBoxApp: App {
    @NSApplicationDelegateAdaptor(VoiceBoxAppDelegate.self) private var appDelegate

    @StateObject private var backend: BackendManager
    @StateObject private var appState: AppState
    @StateObject private var player = AudioPlayer()
    @StateObject private var recorder = AudioRecorder()
    @StateObject private var history = HistoryStore()

    init() {
        AppSettings.registerDefaults()
        let backend = BackendManager()
        _backend = StateObject(wrappedValue: backend)
        _appState = StateObject(wrappedValue: AppState(backend: backend))
    }

    var body: some Scene {
        WindowGroup("VoiceBox", id: "main") {
            RootView()
                .environmentObject(appState)
                .environmentObject(backend)
                .environmentObject(player)
                .environmentObject(recorder)
                .environmentObject(history)
                .task {
                    await backend.connectOnLaunch()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    let wasAwaitingApproval = backend.loginNeedsApproval
                    backend.refreshLoginStatus()
                    if wasAwaitingApproval, backend.startsAtLogin, !backend.loginNeedsApproval {
                        Task { await backend.connectOnLaunch() }
                    }
                    // One-shot checks instead of background polling.
                    backend.verifyConnection()
                    appState.syncLoadedModels()
                }
        }
        // Fixed size: the window takes RootView's fixed frame and can't be resized.
        .windowResizability(.contentSize)
        // RootView draws its own title-bar row; WindowChromeConfigurator hides the title and
        // keeps an empty compact toolbar so the traffic lights center in that 38pt row.
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands { VoiceBoxCommands(app: appState, backend: backend, player: player) }

        Settings {
            SettingsView()
                .environmentObject(appState)
                .environmentObject(backend)
                .environmentObject(player)
                .environmentObject(recorder)
                .environmentObject(history)
        }
    }
}

struct VoiceBoxCommands: Commands {
    @ObservedObject var app: AppState
    @ObservedObject var backend: BackendManager
    @ObservedObject var player: AudioPlayer

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        // The title bar's toolbar is empty, so there's nothing to show, hide or customize.
        CommandGroup(replacing: .toolbar) {}

        CommandGroup(after: .newItem) {
            Button("Open Audio File…") {
                app.selectedTask = .stt
                post(.voiceBoxOpenAudioFile)
            }
            .keyboardShortcut("o")
        }

        CommandMenu("Audio") {
            Button(app.selectedTask == .stt ? "Transcribe" : "Generate Speech") {
                post(.voiceBoxPrimaryAction)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!primaryActionEnabled)

            // No bare-Space key equivalent here: it would swallow spaces typed in text editors.
            // Feature views handle Space via `.onKeyPress(.space)` when no text field is focused.
            Button(player.isPlaying ? "Pause" : "Play") {
                player.togglePlayPause()
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(!player.hasAudio)

            Button("Record") {
                app.selectedTask = .stt
                post(.voiceBoxToggleRecording)
            }
            .keyboardShortcut("r")
        }

        CommandGroup(before: .sidebar) {
            ForEach(WorkspaceTask.allCases) { task in
                Button(task.title) { app.selectedTask = task }
                    .keyboardShortcut(task.shortcut)
            }
            Button("Browse Models…") { app.modelBrowserTask = app.selectedTask.modelTask }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(!app.isBackendReady)
            Divider()
        }

        CommandMenu("Local LLM Service") {
            Button("Start Service") { backend.startIfNeeded() }
                .disabled(!backend.isInstalled || app.backendStatus.isReady || app.backendStatus.isBusy)
            Button("Restart Service") { Task { await backend.restart() } }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!backend.isInstalled || app.backendStatus.isBusy)
            Button("Stop Service") { Task { await backend.stop() } }
                .disabled(!app.backendStatus.isReady)
            Divider()
            Button("Refresh Models") { Task { await app.refreshAll() } }
                .disabled(!app.isBackendReady)
            Button("Show Service Log") { NSWorkspace.shared.open(backend.logFileURL) }
            Button("Open Data Folder") { NSWorkspace.shared.open(AppPaths.appSupport) }
            Button("Open Model Directory") { NSWorkspace.shared.open(AppPaths.hfCache) }
        }
    }

    /// Speech to Text also uses ⌘↩ to stop a recording, which works without the service.
    private var primaryActionEnabled: Bool {
        switch app.selectedTask {
        case .tts: return app.isBackendReady
        case .stt: return true
        }
    }

    private func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: nil)
    }
}
