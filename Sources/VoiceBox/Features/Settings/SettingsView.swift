import AppKit
import SwiftUI

/// The standard macOS Settings window (⌘,).
struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsTab()
                .tabItem { Label("General", systemImage: "gearshape") }
            ModelsSettingsTab()
                .tabItem { Label("Models", systemImage: "square.stack.3d.up") }
            EngineSettingsTab()
                .tabItem { Label("Engine", systemImage: "cpu") }
            AboutSettingsTab()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 540)
        .scenePadding()
    }
}

// MARK: - General

private struct GeneralSettingsTab: View {
    @EnvironmentObject private var history: HistoryStore
    @EnvironmentObject private var player: AudioPlayer

    @AppStorage(SettingsKey.defaultSpeed) private var defaultSpeed = 1.0
    @AppStorage(SettingsKey.autoplay) private var autoplay = true
    @AppStorage(SettingsKey.launchBackendOnStart) private var launchBackendOnStart = true
    @AppStorage(SettingsKey.saveToHistory) private var saveToHistory = true

    @State private var confirmClear = false

    var body: some View {
        Form {
            Section("Speech") {
                LabeledContent("Default speed") {
                    HStack(spacing: Theme.Spacing.sm) {
                        Slider(value: $defaultSpeed, in: 0.5...2.0, step: 0.05) {
                            EmptyView()
                        } minimumValueLabel: {
                            Image(systemName: "tortoise").foregroundStyle(.secondary)
                        } maximumValueLabel: {
                            Image(systemName: "hare").foregroundStyle(.secondary)
                        }
                        .frame(minWidth: 180)
                        Text(String(format: "%.2f×", defaultSpeed))
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)
                    }
                }
                .help("Speaking rate used for new generations")
                Toggle("Play speech automatically when it's ready", isOn: $autoplay)
            }

            Section {
                Toggle("Start the engine when VoiceBox opens", isOn: $launchBackendOnStart)
            } header: {
                Text("Startup")
            } footer: {
                Text("When off, start the engine from the sidebar or the Engine menu.")
                    .settingsFootnote()
            }

            Section {
                Toggle("Save generated speech and transcripts", isOn: $saveToHistory)
                LabeledContent("Saved items") {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text("\(history.entries.count) · \(formatBytes(history.totalAudioBytes))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button("Show") { NSWorkspace.shared.open(history.directory) }
                        Button("Clear…", role: .destructive) { confirmClear = true }
                            .disabled(history.entries.isEmpty)
                    }
                }
            } header: {
                Text("History")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Clear all history?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear All History", role: .destructive) {
                player.stop()
                history.clear()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes \(history.entries.count) items and their audio files.")
        }
    }
}

// MARK: - Models

private struct ModelsSettingsTab: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager

    @AppStorage(SettingsKey.hfToken) private var hfToken = ""
    @State private var tokenDraft = ""
    @State private var tokenSaved = false

    var body: some View {
        Form {
            Section("Defaults") {
                Picker("Text to speech", selection: $app.selectedTTSModelID) {
                    modelOptions(app.installedTTSModels, selected: app.selectedTTSModelID)
                }
                .disabled(app.installedTTSModels.isEmpty)
                Picker("Speech to text", selection: $app.selectedSTTModelID) {
                    modelOptions(app.installedSTTModels, selected: app.selectedSTTModelID)
                }
                .disabled(app.installedSTTModels.isEmpty)
            }

            Section {
                LabeledContent("Location") {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(abbreviatedPath(storagePath))
                            .font(Theme.Typography.mono)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(storagePath)
                        Button("Show in Finder") { revealStorage() }
                    }
                }
                LabeledContent("Models on disk") {
                    Text(app.storage.map { formatBytes($0.totalBytes) } ?? (app.isBackendReady ? "Calculating…" : "—"))
                        .monospacedDigit()
                }
                LabeledContent("Installed models") {
                    Text("\(app.installedModels.count)").monospacedDigit()
                }
                if let free = app.storage?.diskFreeBytes {
                    LabeledContent("Free disk space") {
                        Text(formatBytes(free)).monospacedDigit()
                    }
                }
                HStack {
                    Spacer()
                    Button("Manage Models…") {
                        app.selectedSection = .models
                        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.makeKeyAndOrderFront(nil)
                    }
                }
            } header: {
                Text("Storage")
            }

            Section {
                SecureField("Access token", text: $tokenDraft, prompt: Text("hf_…"))
                    .onSubmit(saveToken)
                HStack(spacing: Theme.Spacing.sm) {
                    if tokenSaved {
                        Label("Saved — engine restarted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Theme.Colors.success)
                            .font(.callout)
                            .transition(.opacity)
                    } else if !hfToken.isEmpty {
                        Label("A token is set", systemImage: "key.fill")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    }
                    Spacer()
                    if !hfToken.isEmpty {
                        Button("Remove") {
                            tokenDraft = ""
                            saveToken()
                        }
                    }
                    Button("Save", action: saveToken)
                        .keyboardShortcut(.defaultAction)
                        .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines) == hfToken)
                }
            } header: {
                Text("Hugging Face")
            } footer: {
                HStack(spacing: 4) {
                    Text("Optional. Needed only for gated models. Stored locally;")
                    Link("create a token", destination: URL(string: "https://huggingface.co/settings/tokens")!)
                }
                .settingsFootnote()
            }
        }
        .formStyle(.grouped)
        .onAppear { tokenDraft = hfToken }
        .task { await app.refreshStorage() }
    }

    @ViewBuilder
    private func modelOptions(_ models: [ModelInfo], selected: String) -> some View {
        if models.isEmpty {
            Text("No models installed").tag(selected)
        } else {
            ForEach(models) { model in
                Text(model.name).tag(model.id)
            }
            if !models.contains(where: { $0.id == selected }) {
                Text(app.model(id: selected)?.name ?? selected).tag(selected)
            }
        }
    }

    private var storagePath: String {
        app.storage?.cacheDir ?? AppPaths.hfCache.path
    }

    private func abbreviatedPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    private func revealStorage() {
        let url = URL(fileURLWithPath: storagePath)
        AppPaths.ensureDirectory(url)
        NSWorkspace.shared.open(url)
    }

    private func saveToken() {
        let trimmed = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != hfToken else { return }
        hfToken = trimmed
        tokenDraft = trimmed
        // The token is passed to the engine via its environment, so restart it if running.
        if backend.isInstalled, backend.status.isReady || backend.status == .starting {
            Task { await backend.restart() }
            withAnimation { tokenSaved = true }
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                withAnimation { tokenSaved = false }
            }
        }
    }
}

// MARK: - Engine

private struct EngineSettingsTab: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager

    @State private var confirmReinstall = false
    @State private var isWorking = false

    var body: some View {
        Form {
            Section("Status") {
                LabeledContent("Engine") {
                    StatusPill(status: backend.status)
                }
                if case .failed(let message) = backend.status {
                    Text(message)
                        .font(Theme.Typography.mono)
                        .foregroundStyle(Theme.Colors.danger)
                        .textSelection(.enabled)
                        .lineLimit(8)
                }
                LabeledContent("Compute device") { Text(deviceLabel) }
                LabeledContent("Address") {
                    Text(backend.port.map { "127.0.0.1:\($0)" } ?? "—")
                        .font(Theme.Typography.mono)
                        .textSelection(.enabled)
                }
            }

            Section("Versions") {
                LabeledContent("Engine") { Text(backend.health?.version ?? "—").monospacedDigit() }
                LabeledContent("Python") { Text(backend.health?.python ?? "—").monospacedDigit() }
                LabeledContent("PyTorch") { Text(backend.health?.torch ?? "—").monospacedDigit() }
            }

            Section {
                HStack(spacing: Theme.Spacing.sm) {
                    primaryControl
                    Button("Show Log") { NSWorkspace.shared.open(backend.logFileURL) }
                        .help(backend.logFileURL.path)
                    Button("Open Data Folder") { NSWorkspace.shared.open(AppPaths.appSupport) }
                    Spacer()
                    if isWorking || backend.status.isBusy {
                        ProgressView().controlSize(.small)
                    }
                }
            } header: {
                Text("Controls")
            }

            Section {
                LabeledContent("Environment") {
                    Text(abbreviated(AppPaths.venv.path))
                        .font(Theme.Typography.mono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(AppPaths.venv.path)
                }
                HStack {
                    Text(backend.isInstalled ? "Installed" : "Not installed")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(backend.isInstalled ? "Reinstall Environment…" : "Set Up Environment…") {
                        if backend.isInstalled { confirmReinstall = true } else { reinstall() }
                    }
                    .disabled(backend.isSettingUp || isWorking)
                }
            } header: {
                Text("Python Environment")
            } footer: {
                Text("Reinstalling removes the Python environment and downloads it again (a few GB). Downloaded models are kept.")
                    .settingsFootnote()
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Reinstall the Python environment?", isPresented: $confirmReinstall, titleVisibility: .visible) {
            Button("Reinstall", role: .destructive, action: reinstall)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The engine will stop and its packages will be downloaded again. Your models and history are not affected.")
        }
    }

    @ViewBuilder
    private var primaryControl: some View {
        switch backend.status {
        case .ready:
            Button("Restart Engine") { run { await backend.restart() } }
            Button("Stop") { run { await backend.stop() } }
        case .starting, .installing:
            Button("Starting…") {}.disabled(true)
        case .stopped, .failed:
            Button("Start Engine") { run { await backend.start() } }
                .disabled(!backend.isInstalled)
        case .notInstalled:
            Button("Start Engine") {}.disabled(true)
        }
    }

    private var deviceLabel: String {
        guard let device = backend.health?.device else { return "—" }
        switch device.lowercased() {
        case "mps": return "Apple GPU (Metal)"
        case "cpu": return "CPU"
        case "cuda": return "CUDA GPU"
        default: return device
        }
    }

    private func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        isWorking = true
        Task {
            await work()
            isWorking = false
        }
    }

    private func reinstall() {
        run {
            do {
                if backend.isInstalled { try await backend.removeEnvironment() }
                // Open the main window so the user sees SetupView's progress.
                app.selectedSection = .speak
                await backend.runSetup()
            } catch {
                app.report(error, context: "Couldn't remove the Python environment")
            }
        }
    }
}

// MARK: - About

private struct AboutSettingsTab: View {
    var body: some View {
        VStack(spacing: Theme.Spacing.md) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
            VStack(spacing: Theme.Spacing.xxs) {
                Text("VoiceBox")
                    .font(Theme.Typography.title)
                Text("Version \(version)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Text("Private, on-device text to speech and transcription. Models run locally with Hugging Face Transformers — your text and audio never leave this Mac.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
            HStack(spacing: Theme.Spacing.lg) {
                Link("Hugging Face", destination: URL(string: "https://huggingface.co/models?pipeline_tag=text-to-speech")!)
                Link("Kokoro", destination: URL(string: "https://huggingface.co/hexgrad/Kokoro-82M")!)
                Link("Whisper", destination: URL(string: "https://huggingface.co/openai/whisper-small")!)
            }
            .font(.callout)
            .padding(.top, Theme.Spacing.xs)
            Text("Model licenses are set by their authors. Check each model's page before commercial use.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(Theme.Spacing.xl)
        .frame(maxWidth: .infinity)
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        if let build = info?["CFBundleVersion"] as? String, build != short { return "\(short) (\(build))" }
        return short
    }
}

private extension View {
    func settingsFootnote() -> some View {
        font(.caption).foregroundStyle(.secondary)
    }
}
