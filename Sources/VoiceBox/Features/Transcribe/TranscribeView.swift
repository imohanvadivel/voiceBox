import SwiftUI
import UniformTypeIdentifiers

/// Speech-to-text panel of the single-page workspace, in the editor layout.
///
/// Top to bottom: two compact input panes side by side (Record | Drop or choose a file) with a
/// hairline between them; the option strip — model chip, ⚙ Options, language, Translate and the
/// model's basic settings (timestamps) on the left, status and Transcribe on the right; then the
/// transcript pane with Copy / Export. Only one thing happens at a time: recording, opening a file
/// or transcribing each lock the other inputs until they finish.
struct TranscribeView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var recorder: AudioRecorder
    @EnvironmentObject private var history: HistoryStore
    @ObservedObject private var session = TranscribeSession.shared
    @ObservedObject private var capabilityStore = ModelCapabilitiesStore.shared
    @ObservedObject private var paramStore = ModelParamStore.shared

    @AppStorage(SettingsKey.sttLanguage) private var language = ""
    /// Used only when the service can't describe the model's settings.
    @AppStorage(SettingsKey.sttTimestamps) private var legacyTimestamps = false
    @AppStorage(TranscribeSettingsKey.translate) private var translate = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showPreparation = false
    @State private var showImporter = false
    @State private var isDropTargeted = false
    @FocusState private var focused: Bool

    /// Height of the input row in every state (choose, recording, loaded), so nothing below jumps.
    static let inputHeight: CGFloat = 128

    /// Recording, opening a file or transcribing.
    private var isBusy: Bool { recorder.isRecording || session.phase != .idle || session.waitingForModel != nil }

    private var modelID: String { app.selectedSTTModelID }

    /// Options follow the model the chip shows; with nothing loaded every option is offered.
    private var activeModel: ModelInfo? {
        let id = modelID
        return app.isInstalled(id) && (app.isLoaded(id) || app.isLoadingModel(id) || app.canReloadAfterIdle(id))
            ? app.selectedSTTModel : nil
    }
    private var capabilities: TranscribeCapabilities { .of(activeModel) }

    // MARK: Model settings from the service

    private var capabilityKey: String? {
        guard app.isBackendReady, app.isInstalled(modelID) else { return nil }
        return ModelCapabilitiesStore.key(modelID: modelID, voice: nil, language: nil)
    }

    /// Settings for the shown model; nil while loading (nothing shown) or when unavailable.
    private var modelCapabilities: ModelCapabilities? {
        activeModel == nil ? nil : capabilityStore.parameterSource(for: capabilityKey, modelID: modelID)
    }

    /// The service couldn't describe the model: keep the built-in Timestamps checkbox.
    private var capabilitiesFailed: Bool {
        activeModel != nil && capabilityStore.state(for: capabilityKey) == .failed && modelCapabilities == nil
    }

    /// A run for the selected model. Its options are resolved again if another model is selected
    /// before inference starts (e.g. while a file converts or the model reloads).
    private func makeRun() -> TranscribeRun {
        let (app, capabilityStore, paramStore) = (app, capabilityStore, paramStore)
        let (language, translate, legacyTimestamps) = (language, translate, legacyTimestamps)
        return TranscribeRun(modelID: modelID) { id in
            // Settings go out only when the service described this model (unknown keys are rejected).
            let caps = app.isInstalled(id)
                ? capabilityStore.parameterSource(for: ModelCapabilitiesStore.key(modelID: id, voice: nil, language: nil),
                                                  modelID: id)
                : nil
            return TranscribeOptions.resolve(model: app.model(id: id), capabilities: caps, language: language,
                                             translate: translate, legacyTimestamps: legacyTimestamps,
                                             paramStore: paramStore)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack { inputSection }
                .frame(maxWidth: .infinity)
                .frame(height: Self.inputHeight)
                .animation(reduceMotion ? nil : Theme.Animation.swap, value: session.input?.createdAt)
                .animation(reduceMotion ? nil : Theme.Animation.swap, value: recorder.isRecording)
                .task(id: session.phase == .preparing) {
                    // Short conversions should go straight from chooser to waveform.
                    showPreparation = false
                    guard session.phase == .preparing else { return }
                    try? await Task.sleep(for: .milliseconds(180))
                    if !Task.isCancelled { showPreparation = true }
                }
            Hairline()
            controlStrip
            Hairline()
            if recorder.permission == .denied, !recorder.isRecording {
                PaneNotice(kind: .warning, message: "Microphone access is turned off for VoiceBox.",
                           actionTitle: "Open Settings", action: openMicrophoneSettings)
                Hairline()
            }
            if let message = session.errorMessage {
                PaneNotice(kind: .error, message: message, onDismiss: {
                    session.errorMessage = nil
                })
                .transition(.opacity)
                Hairline()
            }
            ZStack { transcriptPane }
                .animation(reduceMotion ? nil : Theme.Animation.swap, value: session.phase == .transcribing)
                .animation(reduceMotion ? nil : Theme.Animation.swap, value: session.output != nil)
        }
        .background(Theme.Surface.canvas)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : Theme.Animation.quick, value: session.errorMessage)
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls)
        } isTargeted: { isDropTargeted = $0 && !isBusy }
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
        .onChange(of: modelStateKey, initial: true) { _, _ in session.modelStateChanged(app: app, history: history) }
        .task(id: capabilityKey ?? "") {
            guard capabilityKey != nil else { return }
            await capabilityStore.load(modelID: modelID, voice: nil, language: nil, api: app.api)
        }
        .onReceive(NotificationCenter.default.publisher(for: .voiceBoxPrimaryAction)) { _ in
            guard app.selectedTask == .stt else { return }
            if recorder.isRecording { stopRecording() } else { startTranscription() }
        }
    }

    private var modelStateKey: String {
        let id = modelID
        return "\(id)|\(app.isLoaded(id))|\(app.isLoadingModel(id))"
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
                           isBusy: isBusy,
                           onReplace: { showImporter = true },
                           onRecordAgain: startRecording,
                           onClear: { session.reset(player: player) })
                .id(input.createdAt)
                .overlay {
                    if isDropTargeted {
                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 1)
                            .background(Color.accentColor.opacity(0.06))
                            .allowsHitTesting(false)
                    }
                }
                .transition(.opacity)
        } else {
            TranscribeInputChooser(isPreparing: showPreparation,
                                   isDropTargeted: isDropTargeted,
                                   onRecord: startRecording,
                                   onOpen: { showImporter = true })
                .disabled(isBusy)
                .transition(.opacity)
        }
    }

    // MARK: Option strip

    /// Left: model, options, language, translate, settings. Right: status and Transcribe. Wraps when narrow.
    private var controlStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.sm) {
                leftControls
                Spacer(minLength: Theme.Spacing.sm)
                rightControls
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.sm) { leftControls }
                HStack(spacing: Theme.Spacing.sm) {
                    Spacer(minLength: 0)
                    rightControls
                }
            }
        }
        .font(Theme.Dense.ui)
        .controlSize(.small)
        .padding(.horizontal, Theme.Spacing.sm + 2)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 34)
        .background(Theme.Surface.canvas)
    }

    @ViewBuilder
    private var leftControls: some View {
        ModelChip(task: .stt, disabled: isBusy)
        if let caps = modelCapabilities, let model = activeModel {
            ModelOptionsButton(modelID: model.id, modelName: model.name, parameters: caps.advancedParameters,
                               modelLoaded: app.isLoaded(model.id))
                .disabled(isBusy)
        }
        languagePicker
        Toggle("Translate to English",
               isOn: Binding(get: { translate && capabilities.canTranslate }, set: { translate = $0 }))
            .toggleStyle(.checkbox)
            .disabled(isBusy || !capabilities.canTranslate)
            .help(translateHelp)
            .fixedSize()
        Group {
            if let caps = modelCapabilities {
                InlineParamControls(parameters: caps.basicParameters, modelID: modelID,
                                    modelLoaded: app.isLoaded(modelID))
            } else if activeModel == nil || capabilitiesFailed {
                Toggle("Timestamps", isOn: $legacyTimestamps)
                    .toggleStyle(.checkbox)
                    .help("Split the transcript into timed segments you can click to replay, and export subtitles")
                    .fixedSize()
            }
        }
        .disabled(isBusy)
    }

    /// Native menu: Auto-detect plus the model's languages. Models that understand a single
    /// language show it, disabled, with an explanation.
    @ViewBuilder
    private var languagePicker: some View {
        if capabilities.canChooseLanguage {
            let current = capabilities.options(language: language, timestamps: false, translate: false).language
            Menu {
                Picker("Language", selection: Binding(get: { current }, set: { language = $0 })) {
                    Text(TranscribeLanguage.autoTitle).tag("")
                    Divider()
                    ForEach(capabilities.sortedLanguages, id: \.code) { item in
                        Text(item.name).tag(item.code)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Text(TranscribeLanguage.name(for: current) ?? TranscribeLanguage.autoTitle)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(isBusy)
            .help("Spoken language. Auto-detect works well for most audio.")
            .accessibilityLabel("Language")
        } else {
            let fixed = capabilities.fixedLanguage ?? ""
            Menu {
                EmptyView()
            } label: {
                Text(TranscribeLanguage.name(for: fixed) ?? TranscribeLanguage.autoTitle)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(true)
            .help(fixedLanguageHelp)
            .accessibilityLabel("Language")
        }
    }

    private var fixedLanguageHelp: String {
        let model = activeModel?.name ?? "This model"
        if let name = TranscribeLanguage.name(for: capabilities.fixedLanguage) { return "\(model) only understands \(name)" }
        return "\(model) works out the language on its own"
    }

    private var translateHelp: String {
        if capabilities.canTranslate { return "Write the transcript in English, whatever language is spoken" }
        let model = activeModel?.name ?? "This model"
        if capabilities.fixedLanguage == "en" { return "\(model) only understands English, so there's nothing to translate" }
        return "\(model) can't translate. Load a multilingual Whisper model to translate to English."
    }

    private var rightControls: some View {
        let reason = session.blockReason(app: app, isRecording: recorder.isRecording)
        // While busy, Cancel takes Transcribe's place, so the strip stays as wide as it was and
        // doesn't wrap onto a second row.
        let busy = session.phase == .transcribing || session.waitingForModel != nil
        return HStack(spacing: Theme.Spacing.sm) {
            statusText
            if busy {
                Button("Cancel") { session.cancel() }
                    .buttonStyle(.compact)
                    .keyboardShortcut(.escape, modifiers: [])
                    .help("Stop transcribing (Esc)")
            } else {
                Button("Transcribe") { startTranscription() }
                    .buttonStyle(.compactProminent)
                    .disabled(reason != nil)
                    .help(reason ?? "Transcribe (⌘↩)")
                    // Disabled controls don't show tooltips on macOS; a transparent overlay carries the reason.
                    .overlay {
                        if let reason { Color.clear.contentShape(Rectangle()).help(reason) }
                    }
                    .accessibilityHint(reason ?? "")
            }
        }
    }

    /// A spinner and the elapsed time while busy (the transcript pane says "Transcribing…"),
    /// otherwise the selected audio's length.
    @ViewBuilder
    private var statusText: some View {
        Group {
            if session.phase == .transcribing {
                HStack(spacing: Theme.Spacing.xs) {
                    ProgressView().controlSize(.mini)
                    // The only timer on this panel, and it exists only while transcribing.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let elapsed = session.transcribeStartedAt.map { context.date.timeIntervalSince($0) } ?? 0
                        Text(Format.duration(elapsed))
                    }
                }
                .help("Transcribing with \(app.selectedSTTModel?.name ?? "the selected model")")
            } else if session.waitingForModel != nil {
                HStack(spacing: Theme.Spacing.xs) {
                    ProgressView().controlSize(.mini)
                    Text("Loading…")
                }
                .help("Loading \(app.selectedSTTModel?.name ?? "the model") before transcribing")
            } else if showPreparation && session.input != nil {
                ProgressView().controlSize(.mini).help("Opening audio…")
            } else if let input = session.input, let duration = input.duration {
                Text(Format.duration(duration))
                    .help("\(input.displayName) · \(Format.duration(duration)) long")
            }
        }
        .font(Theme.Dense.digits)
        .foregroundStyle(Theme.Surface.textSecondary)
        .fixedSize()
    }

    // MARK: Transcript

    @ViewBuilder
    private var transcriptPane: some View {
        if session.phase != .transcribing, let output = session.output {
            TranscriptResultView(output: output, fallbackDuration: session.input?.duration)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
        } else {
            VStack(spacing: Theme.Spacing.xs) {
                if session.phase == .transcribing || session.waitingForModel != nil {
                    ProgressView().controlSize(.small)
                    Text(session.phase == .transcribing ? "Transcribing…" : "Loading the model…")
                        .font(Theme.Dense.ui)
                        .foregroundStyle(Theme.Surface.textSecondary)
                } else {
                    Text(session.input == nil ? "The transcript appears here." : "Audio ready")
                        .font(Theme.Dense.uiMedium)
                        .foregroundStyle(Theme.Surface.textSecondary)
                    Text(session.input == nil ? "Record (⌘R) or open an audio file (⌘O)."
                         : activeModel == nil ? "Choose a transcription model to continue."
                         : "Press Transcribe (⌘↩) to start.")
                        .font(Theme.Dense.ui)
                        .foregroundStyle(Theme.Surface.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.Surface.canvas)
        }
    }

    // MARK: Actions

    private func handlePendingAction() {
        guard let action = session.pendingAction, app.selectedTask == .stt else { return }
        session.pendingAction = nil
        switch action {
        case .toggleRecording: recorder.isRecording ? stopRecording() : startRecording()
        case .openFile: if !isBusy { showImporter = true }
        }
    }

    private func startRecording() {
        guard !isBusy else { return }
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
        guard !isBusy else { return }
        let run = makeRun()
        session.loadFile(url, player: player) { [weak session, weak app, weak player, weak recorder, weak history] in
            guard let session, let app, let player, let recorder, let history,
                  session.canTranscribe(app: app, isRecording: recorder.isRecording) else { return }
            player.stop()
            session.transcribeOrReload(app: app, history: history, run: run)
        }
    }

    private func handleDrop(_ urls: [URL]) -> Bool {
        guard !isBusy, let url = urls.first(where: \.isFileURL) else { return false }
        loadFile(url)
        return true
    }

    /// Starts transcription right away when everything is ready, so record → text is one step.
    private func autoTranscribe() {
        guard session.canTranscribe(app: app, isRecording: recorder.isRecording) else { return }
        startTranscription()
    }

    private func startTranscription() {
        guard session.input != nil, !recorder.isRecording, session.phase == .idle else { return }
        player.stop()
        session.transcribeOrReload(app: app, history: history, run: makeRun())
    }

    private func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}
