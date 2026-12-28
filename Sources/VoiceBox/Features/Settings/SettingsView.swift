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
            ServiceSettingsTab()
                .tabItem { Label("Local LLM Service", systemImage: "cpu") }
            AboutSettingsTab()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 520)
        .font(Theme.Dense.ui)
        .controlSize(.small)
        .scenePadding()
    }
}

// MARK: - General

private struct GeneralSettingsTab: View {
    @EnvironmentObject private var backend: BackendManager

    @AppStorage(SettingsKey.defaultSpeed) private var defaultSpeed = 1.0
    @AppStorage(SettingsKey.autoplay) private var autoplay = true
    @AppStorage(SettingsKey.launchBackendOnStart) private var launchBackendOnStart = true

    @State private var loginError: String?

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
                            .font(Theme.Dense.digits)
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)
                    }
                }
                .help("Speaking rate for models you haven't picked a speed for in the Text to Speech strip")
                Toggle("Play speech automatically when it's ready", isOn: $autoplay)
            }

            Section {
                Toggle("Start Local LLM Service at login", isOn: Binding(
                    get: { backend.startsAtLogin },
                    set: { enabled in
                        Task {
                            do { try await backend.setStartsAtLogin(enabled) }
                            catch { loginError = error.localizedDescription }
                        }
                    }
                ))
                .disabled((!backend.canStartAtLogin && !backend.startsAtLogin) || backend.isUpdatingLogin || backend.isSettingUp)
                if backend.isUpdatingLogin {
                    ProgressView("Updating background service…").controlSize(.small)
                }
                if backend.loginNeedsApproval {
                    Text("Allow VoiceBox to run in the background in macOS Login Items.")
                        .foregroundStyle(.secondary)
                    Button("Open Login Items Settings") { backend.openLoginSettings() }
                }
                if !backend.canStartAtLogin {
                    Text("Complete setup and open the built VoiceBox.app to enable login startup.")
                        .font(Theme.Dense.small).foregroundStyle(.secondary)
                }
                Toggle("Start the service when VoiceBox opens", isOn: $launchBackendOnStart)
                    .disabled(backend.startsAtLogin)
            } header: {
                Text("Startup")
            } footer: {
                Text("Login startup runs the service in the background, even after you quit VoiceBox. Opening VoiceBox connects to it. Models load when first used.")
                    .settingsFootnote()
            }
        }
        .formStyle(.grouped)
        .denseSettingsForm()
        .alert("Couldn't update login startup", isPresented: Binding(
            get: { loginError != nil }, set: { if !$0 { loginError = nil } }
        )) {
            Button("OK", role: .cancel) { loginError = nil }
        } message: {
            Text(loginError ?? "")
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
    @State private var serviceBytes: Int64?
    @State private var historyBytes: Int64?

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
                LabeledContent("Model location") {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(abbreviatedPath(storagePath))
                            .font(Theme.Dense.mono)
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
                LabeledContent("Speech engine and cache") {
                    Text(serviceBytes.map { formatBytes($0) } ?? "Calculating…").monospacedDigit()
                }
                LabeledContent("History") {
                    Text(historyBytes.map { formatBytes($0) } ?? "Calculating…").monospacedDigit()
                }
                if let free = app.storage?.diskFreeBytes {
                    LabeledContent("Free disk space") {
                        Text(formatBytes(free)).monospacedDigit()
                    }
                }
                HStack {
                    Spacer()
                    Button("Browse Models…") {
                        app.modelBrowserTask = app.selectedTask.modelTask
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
                        Label("Saved — service restarted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Theme.Colors.success)
                            .font(Theme.Dense.ui)
                            .transition(.opacity)
                    } else if !hfToken.isEmpty {
                        Label("A token is set", systemImage: "key.fill")
                            .foregroundStyle(.secondary)
                            .font(Theme.Dense.ui)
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
                    Text("Optional. Stored locally for Hub requests.")
                    Link("Create a token", destination: URL(string: "https://huggingface.co/settings/tokens")!)
                }
                .settingsFootnote()
            }
        }
        .formStyle(.grouped)
        .denseSettingsForm()
        .onAppear { tokenDraft = hfToken }
        .task { await app.refreshStorage() }
        .task(id: backend.isSettingUp) {
            // Only walk the runtime when Settings is visible, away from the main thread.
            let worker = Task.detached(priority: .utility) {
                let service = Self.allocatedBytes(in: AppPaths.venv) + Self.allocatedBytes(in: AppPaths.pycache)
                return (service, Self.allocatedBytes(in: AppPaths.history))
            }
            let bytes = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { (serviceBytes, historyBytes) = bytes }
        }
    }

    nonisolated private static func allocatedBytes(in directory: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys)) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in files {
            if Task.isCancelled { break }
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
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
        // The token is passed to the service via its environment, so restart it if running.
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

// MARK: - Local LLM service

private struct ServiceSettingsTab: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager

    @State private var confirmReinstall = false
    @State private var isWorking = false

    var body: some View {
        Form {
            Section("Status") {
                LabeledContent("Local LLM Service") {
                    StatusPill(status: backend.status)
                }
                if case .failed(let message) = backend.status {
                    Text(message)
                        .font(Theme.Dense.mono)
                        .foregroundStyle(Theme.Colors.danger)
                        .textSelection(.enabled)
                        .lineLimit(8)
                }
                LabeledContent("Compute device") { Text(deviceLabel) }
                LabeledContent("Runs") {
                    Text(backend.isBackgroundService ? "In the background" : "With VoiceBox")
                }
                LabeledContent("Address") {
                    Text(backend.port.map { "127.0.0.1:\($0)" } ?? "—")
                        .font(Theme.Dense.mono)
                        .textSelection(.enabled)
                }
            }

            // Diagnostic details, useful when reporting a problem.
            Section("Versions") {
                LabeledContent("Local LLM Service") { Text(backend.health?.version ?? "—").monospacedDigit() }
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
                        .font(Theme.Dense.mono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(AppPaths.venv.path)
                }
                HStack {
                    Text(backend.isInstalled ? "Installed" : "Not installed")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(backend.isInstalled ? "Reinstall Service…" : "Set Up Service…") {
                        if backend.isInstalled { confirmReinstall = true } else { reinstall() }
                    }
                    .disabled(backend.isSettingUp || isWorking || backend.status.isBusy || backend.isUpdatingLogin)
                }
            } header: {
                Text("Installation")
            } footer: {
                Text("Reinstalling replaces the speech engine and its cache (about 1 GB). Your models and history are kept.")
                    .settingsFootnote()
            }
        }
        .formStyle(.grouped)
        .denseSettingsForm()
        .confirmationDialog("Reinstall the local LLM service?", isPresented: $confirmReinstall, titleVisibility: .visible) {
            Button("Reinstall", role: .destructive, action: reinstall)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The service will stop and its packages will be downloaded again. Your models and history are not affected.")
        }
    }

    @ViewBuilder
    private var primaryControl: some View {
        switch backend.status {
        case .ready:
            Button("Restart Service") { run { await backend.restart() } }
            Button("Stop") { run { await backend.stop() } }
        case .starting, .installing:
            Button("Starting…") {}.disabled(true)
        case .stopped, .failed:
            Button("Start Service") { run { await backend.start() } }
                .disabled(!backend.isInstalled)
        case .notInstalled:
            Button("Start Service") {}.disabled(true)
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
        run { await backend.runSetup(reinstall: true) }
    }
}

// MARK: - About

private struct AboutSettingsTab: View {
    var body: some View {
        VStack(spacing: Theme.Spacing.md) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
            VStack(spacing: Theme.Spacing.xxs) {
                Text("VoiceBox")
                    .font(.system(size: 15, weight: .semibold))
                Text("Version \(version)")
                    .font(Theme.Dense.digits)
                    .foregroundStyle(.secondary)
            }
            Text("Private, on-device text to speech and transcription. Open models from Hugging Face run locally, so your text and audio never leave this Mac.")
                .font(Theme.Dense.ui)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
            HStack(spacing: Theme.Spacing.lg) {
                Link("Hugging Face", destination: URL(string: "https://huggingface.co/models?pipeline_tag=text-to-speech")!)
                Link("Kokoro", destination: URL(string: "https://huggingface.co/hexgrad/Kokoro-82M")!)
                Link("Whisper", destination: URL(string: "https://huggingface.co/openai/whisper-small")!)
            }
            .font(Theme.Dense.ui)
            .padding(.top, Theme.Spacing.xs)
            Text("Model licenses are set by their authors. Check each model's page before commercial use.")
                .font(Theme.Dense.small)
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
        font(Theme.Dense.small).foregroundStyle(.secondary)
    }

    /// Native grouped form with 12pt rows and small controls.
    func denseSettingsForm() -> some View {
        font(Theme.Dense.ui).controlSize(.small)
    }
}
