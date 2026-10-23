import SwiftUI
import UniformTypeIdentifiers

/// Speech-to-text screen: record or drop audio, pick model/language/options, read and export the transcript.
struct TranscribeView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var recorder: AudioRecorder
    @EnvironmentObject private var history: HistoryStore
    @ObservedObject private var session = TranscribeSession.shared

    @AppStorage(SettingsKey.sttLanguage) private var language = ""
    @AppStorage(SettingsKey.sttTimestamps) private var timestamps = false
    @AppStorage(TranscribeSettingsKey.translate) private var translate = false

    @State private var showImporter = false
    @State private var isDropTargeted = false
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                header
                if app.installedSTTModels.isEmpty && app.isBackendReady && app.hasLoadedInstalledModels {
                    noModelState
                } else {
                    optionsBar
                    inputSection
                    if let message = session.errorMessage {
                        InlineBanner(kind: .error, message: message, actionTitle: "Dismiss") {
                            withAnimation(Theme.Animation.quick) { session.errorMessage = nil }
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    if session.input != nil || session.phase == .transcribing { actionRow }
                    if let output = session.output {
                        TranscriptResultView(output: output, fallbackDuration: session.input?.duration)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
            }
            .padding(Theme.Spacing.screen)
            .frame(maxWidth: Theme.Layout.contentMaxWidth)
            .frame(maxWidth: .infinity)
            .animation(Theme.Animation.standard, value: session.phase)
            .animation(Theme.Animation.standard, value: session.input)
            .animation(Theme.Animation.standard, value: recorder.isRecording)
            .animation(Theme.Animation.standard, value: session.output?.result.text)
            .animation(Theme.Animation.quick, value: session.errorMessage)
        }
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("Transcribe")
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls)
        } isTargeted: { isDropTargeted = $0 }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: TranscribeAudioConverter.contentTypes,
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { loadFile(url) }
            case .failure(let error): session.errorMessage = error.localizedDescription
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) {
            guard let url = session.input?.url ?? session.output?.inputURL, !recorder.isRecording else { return .ignored }
            player.toggle(url)
            return .handled
        }
        .onAppear {
            focused = true
            session.recoverLaunchCommandIfNeeded()
            handlePendingAction()
        }
        .onChange(of: session.pendingAction) { _, _ in handlePendingAction() }
        .onReceive(NotificationCenter.default.publisher(for: .voiceBoxPrimaryAction)) { _ in
            if recorder.isRecording { stopRecording() } else { startTranscription() }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Transcribe").font(Theme.Typography.largeTitle)
                Text("Turn speech into text, privately on your Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if !app.installedSTTModels.isEmpty { modelPicker }
            if session.input != nil || session.output != nil {
                Button {
                    recorder.cancel()
                    session.reset(player: player)
                } label: {
                    Label("New", systemImage: "plus")
                }
                .buttonStyle(.secondary)
                .disabled(session.phase == .transcribing)
                .help("Start over with new audio")
            }
        }
    }

    private var modelPicker: some View {
        Menu {
            Picker("Model", selection: $app.selectedSTTModelID) {
                ForEach(app.installedSTTModels) { model in
                    Text(model.name + (model.sizeBytes.map { "  ·  \(Format.bytes($0))" } ?? "")).tag(model.id)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Get More Models…") { app.selectedSection = .models }
        } label: {
            Label(app.selectedSTTModel?.name ?? "Choose Model", systemImage: "cpu")
        }
        .menuStyle(.button)
        .fixedSize()
        .disabled(session.phase == .transcribing)
        .help("Speech-to-text model")
    }

    // MARK: Options

    private var optionsBar: some View {
        // One row when there's room; in narrow windows the toggles move under the language picker.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.lg) {
                languagePicker
                translateToggle
                timestampsToggle
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                languagePicker
                HStack(spacing: Theme.Spacing.lg) {
                    translateToggle
                    timestampsToggle
                }
            }
        }
        .font(.callout)
        .disabled(session.phase == .transcribing)
        .onAppear { validateLanguage() }
    }

    private var languagePicker: some View {
        Picker(selection: $language) {
            Text(TranscribeLanguage.auto.name).tag(TranscribeLanguage.auto.code)
            Divider()
            ForEach(TranscribeLanguage.common) { Text($0.name).tag($0.code) }
        } label: {
            Label("Language", systemImage: "globe")
        }
        .fixedSize()
        .help("Spoken language. Auto-detect works well for most audio.")
    }

    private var translateToggle: some View {
        Toggle(isOn: $translate) {
            Text("Translate to English")
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(!supportsTranslation)
        .help(supportsTranslation
              ? "Output an English translation instead of the original language"
              : "This model only supports English")
        .fixedSize()
    }

    private var timestampsToggle: some View {
        Toggle(isOn: $timestamps) {
            Text("Timestamps")
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .help("Split the transcript into timestamped segments you can click to replay")
        .fixedSize()
    }

    /// English-only checkpoints (e.g. "whisper-small.en") can't translate.
    private var supportsTranslation: Bool {
        guard let id = app.selectedSTTModel?.id.lowercased() else { return true }
        if id.hasSuffix(".en") { return false }
        if let engine = app.selectedSTTModel?.engine, engine != "whisper" { return false }
        return true
    }

    private func validateLanguage() {
        if !language.isEmpty, !TranscribeLanguage.common.contains(where: { $0.code == language }) {
            language = ""
        }
    }

    // MARK: Input

    @ViewBuilder
    private var inputSection: some View {
        if recorder.isRecording {
            RecordingPanel(recorder: recorder, onStop: stopRecording, onCancel: { recorder.cancel() })
                .transition(.opacity)
        } else if let input = session.input {
            InputAudioCard(input: input,
                           samples: session.inputSamples,
                           isBusy: session.phase == .transcribing,
                           onReplace: { showImporter = true },
                           onRecordAgain: startRecording,
                           onClear: { session.reset(player: player) })
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                    }
                }
                .transition(.opacity)
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                TranscribeInputChooser(isPreparing: session.phase == .preparing,
                                       isDropTargeted: isDropTargeted,
                                       onRecord: startRecording,
                                       onOpen: { showImporter = true })
                if recorder.permission == .denied {
                    InlineBanner(kind: .warning,
                                 message: "Microphone access is turned off for VoiceBox.",
                                 actionTitle: "Open Settings") { openMicrophoneSettings() }
                } else {
                    engineBanner
                }
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var engineBanner: some View {
        switch app.backendStatus {
        case .starting:
            InlineBanner(kind: .info,
                         message: "The engine is starting. You can record or add audio now and transcribe once it's ready.")
        case .stopped:
            InlineBanner(kind: .warning, message: "The engine is stopped.", actionTitle: "Start Engine") {
                backend.startIfNeeded()
            }
        case .failed(let message):
            InlineBanner(kind: .error,
                         message: "The engine failed to start: \(message.components(separatedBy: "\n").first ?? message)",
                         actionTitle: "Retry") {
                Task { await backend.restart() }
            }
        default:
            EmptyView()
        }
    }

    // MARK: Action row

    private var actionRow: some View {
        HStack(spacing: Theme.Spacing.md) {
            if session.phase == .transcribing {
                Button(role: .cancel) {
                    session.cancel()
                } label: {
                    Text("Cancel")
                }
                .buttonStyle(.secondary)
                .keyboardShortcut(.escape, modifiers: [])
                TranscribingStatus(startedAt: session.transcribeStartedAt,
                                   modelName: app.selectedSTTModel?.name,
                                   audioDuration: session.input?.duration)
            } else {
                Text(readinessHint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                startTranscription()
            } label: {
                Label(session.output == nil ? "Transcribe" : "Transcribe Again",
                      systemImage: session.output == nil ? "text.bubble" : "arrow.clockwise")
            }
            .buttonStyle(.primary(isLoading: session.phase == .transcribing, tint: Theme.Colors.stt))
            .disabled(!canTranscribe)
            .help("Transcribe (⌘↩)")
        }
    }

    private var canTranscribe: Bool {
        session.input != nil && session.phase == .idle && !recorder.isRecording
            && app.isBackendReady && app.selectedSTTModel.map { app.isInstalled($0.id) } == true
    }

    private var readinessHint: String {
        if app.backendStatus.isBusy { return "Waiting for the engine to start…" }
        if !app.isBackendReady { return "Start the engine to transcribe." }
        if session.output != nil { return "Changed options? Run it again." }
        return "Press ⌘↩ to transcribe."
    }

    // MARK: No model

    private var noModelState: some View {
        let model = app.model(id: AppSettings.defaultSTTModel)
        let job = app.isDownloading(AppSettings.defaultSTTModel)
        return VStack(spacing: Theme.Spacing.lg) {
            Image(systemName: "waveform.and.mic")
                .font(.system(size: 44, weight: .light))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Theme.Colors.stt)
            VStack(spacing: Theme.Spacing.xs) {
                Text("No speech-to-text model yet").font(Theme.Typography.title)
                Text("Download Whisper Small to transcribe recordings and audio files in dozens of languages, fully offline.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }
            if let job {
                DownloadProgressView(job: job) { app.cancelDownload(job) }
                    .frame(maxWidth: 320)
                Text("Downloading \(model?.name ?? "Whisper Small")…")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: Theme.Spacing.md) {
                    Button {
                        app.download(modelID: AppSettings.defaultSTTModel)
                    } label: {
                        Label("Download Whisper Small" + (model?.sizeBytes.map { " · \(Format.bytes($0))" } ?? ""),
                              systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.primary(isLoading: false, tint: Theme.Colors.stt))
                    Button("Browse Models") { app.selectedSection = .models }
                        .buttonStyle(.secondary)
                }
            }
        }
        .padding(Theme.Spacing.xxl)
        .frame(maxWidth: .infinity)
        .cardStyle()
    }

    // MARK: Actions

    private func handlePendingAction() {
        guard let action = session.pendingAction, app.selectedSection == .transcribe else { return }
        session.pendingAction = nil
        switch action {
        case .toggleRecording: recorder.isRecording ? stopRecording() : startRecording()
        case .openFile: if !recorder.isRecording && session.phase != .transcribing { showImporter = true }
        }
    }

    private func startRecording() {
        guard !recorder.isRecording, session.phase != .transcribing else { return }
        player.stop()
        session.errorMessage = nil
        Task {
            do {
                try await recorder.start()
            } catch {
                session.errorMessage = error.localizedDescription
            }
        }
    }

    private func stopRecording() {
        let elapsed = recorder.elapsed
        guard let url = recorder.stop() else { return }
        guard elapsed >= 0.4 else {
            try? FileManager.default.removeItem(at: url)
            session.errorMessage = "That recording was too short. Hold on a little longer."
            return
        }
        session.useRecording(url, duration: elapsed, player: player)
        autoTranscribe()
    }

    private func loadFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        session.loadFile(url, player: player) {
            if scoped { url.stopAccessingSecurityScopedResource() }
            autoTranscribe()
        }
        // If loading failed synchronously (unsupported type), release access right away.
        if scoped && session.phase != .preparing { url.stopAccessingSecurityScopedResource() }
    }

    private func handleDrop(_ urls: [URL]) -> Bool {
        guard !recorder.isRecording, session.phase != .transcribing,
              let url = urls.first(where: \.isFileURL) else { return false }
        loadFile(url)
        return true
    }

    /// Starts transcription right away when everything is ready, so record → text is one step.
    private func autoTranscribe() {
        guard canTranscribe else { return }
        startTranscription()
    }

    private func startTranscription() {
        guard session.input != nil, !recorder.isRecording else { return }
        if app.installedSTTModels.isEmpty {
            session.errorMessage = "Download a speech-to-text model first."
            return
        }
        player.stop()
        session.transcribe(app: app, history: history,
                           options: TranscribeOptions(language: language, timestamps: timestamps,
                                                      translate: translate && supportsTranslation))
    }

    private func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// "Transcribing with Whisper Small… 0:04" with a live timer.
private struct TranscribingStatus: View {
    let startedAt: Date?
    let modelName: String?
    let audioDuration: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let elapsed = startedAt.map { context.date.timeIntervalSince($0) } ?? 0
            HStack(spacing: Theme.Spacing.sm) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Transcribing\(modelName.map { " with \($0)" } ?? "")…")
                        .font(.callout.weight(.medium))
                    Text(elapsed > 8 ? "\(Format.duration(elapsed)) · the first run loads the model, later runs are faster"
                                     : Format.duration(elapsed))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}
