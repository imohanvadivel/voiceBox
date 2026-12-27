import AppKit
import SwiftUI

/// Text-to-speech panel of the single-page workspace, laid out like an editor.
///
/// On the left, top to bottom: the editor pane (full-bleed canvas, 13pt mono) and a slim control
/// strip along its bottom edge — model chip, ⚙ Options, voice, speed, language and the model's basic
/// settings on the left; Samples, character count, estimated length and Generate on the right.
/// On the right, past a vertical hairline, the history pane: the generation animation and every take.
struct SpeakView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var history: HistoryStore
    @ObservedObject private var session = SpeakSession.shared
    @ObservedObject private var capabilityStore = ModelCapabilitiesStore.shared

    @State private var editorFocused = false
    @State private var dropTargeted = false
    @State private var focusTrigger = 0

    private var selectedModel: ModelInfo? { app.selectedTTSModel }
    private var modelID: String { app.selectedTTSModelID }
    /// Voice/speed/language only make sense once a model is loaded.
    private var modelReady: Bool { app.isInstalled(modelID) && app.isLoaded(modelID) }
    /// The model chip shows this model (loaded, loading, or released while idle), so its
    /// samples and settings apply.
    private var modelShown: Bool {
        app.isInstalled(modelID)
            && (app.isLoaded(modelID) || app.isLoadingModel(modelID) || app.canReloadAfterIdle(modelID))
    }
    private var selectedVoice: VoiceInfo? { session.selectedVoice(for: modelID) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                editorPane
                Hairline()
                controlStrip
                if let error = session.error {
                    Hairline()
                    PaneNotice(kind: .error, message: error.message,
                               actionTitle: error.suggestsModels ? "Browse Models" : nil,
                               action: error.suggestsModels ? { app.modelBrowserTask = .tts; session.error = nil } : nil,
                               onDismiss: { session.error = nil })
                        .transition(.opacity)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            Hairline(axis: .vertical)
            SpeakHistoryPane(pending: isGenerating ? session.pending : nil,
                             isLoadingModel: session.phase == .loadingModel,
                             startedAt: session.phaseStartedAt ?? Date(),
                             expectedSeconds: session.expectedGenerationSeconds,
                             onCancel: { session.cancel() })
        }
        .background(Theme.Surface.canvas)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Theme.Animation.quick, value: session.error)
        .onReceive(NotificationCenter.default.publisher(for: .voiceBoxPrimaryAction)) { _ in
            guard app.selectedTask == .tts else { return }
            generate()
        }
        .background(SpaceKeyMonitor { handleSpace() })
        .task(id: voiceTaskKey) {
            guard app.isBackendReady, app.isInstalled(modelID) else { return }
            await session.loadVoicesIfNeeded(modelID: modelID, api: app.api)
        }
        .task(id: capabilityKey ?? "") {
            guard let request = capabilityRequest else { return }
            await capabilityStore.load(modelID: request.modelID, voice: request.voice,
                                       language: request.language, api: app.api)
        }
        .onChange(of: starterState, initial: true) { _, _ in syncStarterPassage() }
        .onAppear {
            if session.text.isEmpty { focusTrigger += 1 }
        }
    }

    private var isGenerating: Bool { session.phase.isBusy && session.pending != nil }

    private var voiceTaskKey: String { "\(modelID)|\(app.isBackendReady)|\(app.isInstalled(modelID))" }

    // MARK: - Capabilities

    /// What to fetch capabilities for. Models with voices wait for their voice list, so samples
    /// aren't fetched for the wrong voice first.
    private var capabilityRequest: (modelID: String, voice: String?, language: String?)? {
        guard app.isBackendReady, let model = selectedModel, app.isInstalled(model.id) else { return nil }
        let voicesKnown = !model.supportsVoices || session.voicesByModel[model.id] != nil
            || session.voiceLoadFailures.contains(model.id)
        guard voicesKnown else { return nil }
        return (model.id, selectedVoice?.id, session.language(for: model))
    }

    private var capabilityKey: String? {
        capabilityRequest.map { ModelCapabilitiesStore.key(modelID: $0.modelID, voice: $0.voice, language: $0.language) }
    }

    private var capabilityState: ModelCapabilitiesStore.State? {
        modelShown ? capabilityStore.state(for: capabilityKey) : nil
    }

    /// Samples: only for exactly this model, voice and language.
    private var capabilities: ModelCapabilities? {
        modelShown ? capabilityStore.capabilities(for: capabilityKey) : nil
    }

    /// Settings: this voice's entry, else the model's latest one while another voice loads.
    private var parameterCapabilities: ModelCapabilities? {
        guard modelShown else { return nil }
        return capabilityStore.parameterSource(for: capabilityKey, modelID: modelID)
    }

    /// The service couldn't describe this model: keep the built-in speed menu, send no settings.
    private var capabilitiesFailed: Bool { capabilityState == .failed && parameterCapabilities == nil }

    private var basicParameters: [CapabilityParameter] {
        (parameterCapabilities?.basicParameters ?? []).filter { !SpeakSession.topLevelParamIDs.contains($0.id) }
    }

    /// Speed shows when the model has a speed setting, or (without capabilities) as before.
    private var speedParameter: CapabilityParameter? { parameterCapabilities?.parameter("speed") }
    private var showsSpeed: Bool { speedParameter != nil || capabilitiesFailed }
    /// This model's speed, as a request would send it (1× for models without a speed setting).
    private var currentSpeed: Double { session.speed(for: modelID, capabilities: parameterCapabilities) }

    /// Drives the starter passage: no model / service → neutral; loaded → first sample; loading → unchanged.
    private var starterState: String {
        guard modelShown, app.isBackendReady else { return "starter" }
        switch capabilityState {
        case .loaded?: return "loaded|\(capabilityKey ?? "")"
        case .failed?: return "starter"
        case .loading?, nil: return "waiting"
        }
    }

    private func syncStarterPassage() {
        switch starterState {
        case "starter": session.updateStarterPassage(with: nil)
        case "waiting": break
        default: session.updateStarterPassage(with: capabilities)
        }
    }

    // MARK: - Editor

    private var editorPane: some View {
        ZStack(alignment: .topLeading) {
            SpeechTextEditor(text: $session.text, isFocused: $editorFocused,
                             isDropTargeted: $dropTargeted, focusTrigger: focusTrigger)
            if session.text.isEmpty {
                Text("Type or paste text to speak, or drop a text file…")
                    .font(Theme.Dense.editor)
                    .foregroundStyle(Theme.Surface.textTertiary)
                    .padding(.horizontal, SpeechTextEditor.insets.width)
                    .padding(.vertical, SpeechTextEditor.insets.height)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 140, maxHeight: .infinity)
        .background(Theme.Surface.canvas)
        .overlay {
            if dropTargeted {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.06))
                    .overlay(Rectangle().strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1))
                    .allowsHitTesting(false)
            }
        }
        .animation(Theme.Animation.quick, value: dropTargeted)
    }

    // MARK: - Control strip

    /// Narrow windows first shorten the right side, then wrap it onto a second line.
    private var controlStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.sm) {
                leftControls
                Spacer(minLength: Theme.Spacing.sm)
                rightControls(compact: false)
            }
            HStack(spacing: Theme.Spacing.sm) {
                leftControls
                Spacer(minLength: Theme.Spacing.xs)
                rightControls(compact: true)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.sm) { leftControls }
                HStack(spacing: Theme.Spacing.sm) {
                    Spacer(minLength: 0)
                    rightControls(compact: true)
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
        ModelChip(task: .tts, disabled: session.phase.isBusy)
        if let caps = parameterCapabilities, let model = selectedModel {
            ModelOptionsButton(modelID: model.id, modelName: model.name, parameters: caps.advancedParameters,
                               modelLoaded: app.isLoaded(model.id))
                .disabled(session.phase.isBusy)
        }
        if modelReady {
            Group {
                voiceControl
                if showsSpeed { speedControl }
                languageControl
                InlineParamControls(parameters: basicParameters, modelID: modelID, modelLoaded: app.isLoaded(modelID))
            }
            .disabled(session.phase.isBusy)
        }
    }

    private func rightControls(compact: Bool) -> some View {
        HStack(spacing: compact ? Theme.Spacing.sm : Theme.Spacing.md) {
            if let caps = capabilities, !caps.samples.isEmpty {
                SamplesMenu(samples: caps.samples, compact: compact) { applySample($0) }
                    .disabled(session.phase.isBusy)
            }
            stats(compact: compact)
            generateButton
        }
    }

    private func stats(compact: Bool) -> some View {
        HStack(spacing: compact ? Theme.Spacing.xs : Theme.Spacing.sm) {
            Text(characterCountText(compact: compact))
                .foregroundStyle(session.isOverLimit ? Theme.Colors.danger : Theme.Surface.textSecondary)
                .help("\(session.characterCount.formatted()) of \(SpeakSession.maxCharacters.formatted()) characters")
            let estimate = session.estimatedDuration(speed: currentSpeed)
            if estimate > 0 {
                Text("~\(Format.duration(max(estimate, 1)))")
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .help("Approximate length of the speech")
            }
        }
        .font(Theme.Dense.digits)
        .fixedSize()
    }

    private func characterCountText(compact: Bool) -> String {
        let count = session.characterCount
        if session.isOverLimit {
            return "\(count.formatted()) / \(SpeakSession.maxCharacters.formatted())"
        }
        return compact ? count.formatted() : "\(count.formatted()) chars"
    }

    // MARK: Voice, speed, language (native menus)

    @ViewBuilder
    private var voiceControl: some View {
        let voices = session.voices(for: modelID)
        if !voices.isEmpty {
            let groups = Self.voiceGroups(voices)
            let defaultID = session.voicesByModel[modelID]?.default
            let selection = Binding<String>(
                get: { selectedVoice?.id ?? "" },
                set: { id in
                    if let voice = voices.first(where: { $0.id == id }) { session.selectVoice(voice, for: modelID) }
                })
            Menu {
                if groups.count > 1 {
                    // One submenu per language keeps long lists (Kokoro, Bark) short.
                    ForEach(groups, id: \.language) { group in
                        Menu(group.language) {
                            voicePicker(group.voices, selection: selection, defaultID: defaultID)
                        }
                    }
                } else {
                    voicePicker(voices, selection: selection, defaultID: defaultID)
                }
            } label: {
                Text(selectedVoice?.name ?? "Voice")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Voice (\(voices.count) available)")
            .accessibilityLabel("Voice")
        } else if session.loadingVoices.contains(modelID), selectedModel?.supportsVoices == true {
            ProgressView().controlSize(.mini)
        } else if session.voiceLoadFailures.contains(modelID) {
            Button("Retry Voices") {
                Task { await session.loadVoicesIfNeeded(modelID: modelID, api: app.api, force: true) }
            }
            .buttonStyle(.compact)
            .help("The voice list couldn't be loaded")
        }
    }

    private func voicePicker(_ voices: [VoiceInfo], selection: Binding<String>, defaultID: String?) -> some View {
        Picker("Voice", selection: selection) {
            ForEach(voices) { voice in
                Text(voice.id == defaultID ? "\(voice.name) (default)" : voice.name).tag(voice.id)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    /// Voices grouped by language, in the order the service lists them.
    static func voiceGroups(_ voices: [VoiceInfo]) -> [(language: String, voices: [VoiceInfo])] {
        var order: [String] = []
        var buckets: [String: [VoiceInfo]] = [:]
        for voice in voices {
            let key = LanguageNames.display(voice.language)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(voice)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    private var speedControl: some View {
        let speed = currentSpeed
        let options = Self.speedOptions(including: speed, range: speedRange)
        let id = modelID
        let selection = Binding<Double>(get: { speed }, set: { session.setSpeed($0, for: id) })
        return Menu {
            Picker("Speed", selection: selection) {
                ForEach(options, id: \.self) { speed in
                    Text(speed == 1 ? "1× (normal)" : Self.speedLabel(speed)).tag(speed)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(Self.speedLabel(speed))
                .font(Theme.Dense.digits)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(speedParameter?.help ?? "Speaking speed")
        .accessibilityLabel("Speed")
        .accessibilityValue(Self.speedLabel(speed))
    }

    private var speedRange: ClosedRange<Double>? {
        guard let param = speedParameter, let min = param.min, let max = param.max, max >= min else { return nil }
        return min...max
    }

    /// The menu's steps (within the model's range), plus the current value if it came from elsewhere.
    static func speedOptions(including current: Double, range: ClosedRange<Double>? = nil) -> [Double] {
        var steps = SpeakSession.speedSteps
        if let range { steps = steps.filter(range.contains) }
        return steps.contains(current) ? steps : (steps + [current]).sorted()
    }

    @ViewBuilder
    private var languageControl: some View {
        let options = session.languageOptions(for: selectedModel)
        if let model = selectedModel, !options.isEmpty {
            let current = session.language(for: model)
            let selection = Binding<String?>(get: { current }, set: { session.languageByModel[model.id] = $0 })
            Menu {
                Picker("Language", selection: selection) {
                    Text("Automatic").tag(String?.none)
                    Divider()
                    ForEach(options, id: \.self) { lang in
                        Text(LanguageNames.display(lang)).tag(Optional(lang))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Text(current.map(LanguageNames.short) ?? "Auto")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Language")
            .accessibilityLabel("Language")
        }
    }

    // MARK: Generate

    private var generateButton: some View {
        let enabled = session.canGenerate(app: app)
        return Button("Generate") { generate() }
            .buttonStyle(.compactProminent)
            .disabled(!enabled)
            .help(generateHelp)
            // Disabled controls don't show tooltips on macOS; a transparent overlay carries the reason.
            .overlay {
                if !enabled {
                    Color.clear.contentShape(Rectangle()).help(generateHelp)
                }
            }
            .accessibilityHint(enabled ? "" : generateHelp)
    }

    private var generateHelp: String {
        if session.phase == .loadingModel { return "Loading the model…" }
        if session.phase.isBusy { return "Generating…" }
        if !app.isBackendReady { return "VoiceBox is still starting" }
        if app.isLoadingModel(modelID) { return "Loading the model…" }
        if !modelReady && !SpeakSession.canReload(modelID, app: app) { return "Load a model first" }
        if session.trimmedText.isEmpty { return "Type some text first" }
        if session.isOverLimit { return "Text is too long (up to \(SpeakSession.maxCharacters.formatted()) characters)" }
        return "Generate speech (⌘↩)"
    }

    /// "1×", "1.25×", "0.5×" — no trailing zeros, two decimals at most.
    static func speedLabel(_ speed: Double) -> String {
        let rounded = (speed * 100).rounded() / 100
        var text = String(format: "%.2f", rounded)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "×"
    }

    // MARK: - Actions

    private func applySample(_ sample: ModelCapabilities.Sample) {
        session.applySample(sample)
        focusTrigger += 1
    }

    private func generate() {
        guard session.canGenerate(app: app) else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)
        // Settings are sent only when the service described this model (unknown keys are rejected).
        let caps = app.isInstalled(modelID) ? capabilityStore.parameterSource(for: capabilityKey, modelID: modelID) : nil
        session.generate(app: app, history: history, player: player, capabilities: caps)
    }

    /// Plays or pauses the take in the player, else the newest one.
    private func handleSpace() -> Bool {
        guard app.selectedTask == .tts,
              let url = SpeakHistoryPane.activeTake(in: history, player: player)?.audioURL else { return false }
        player.toggle(url)
        return true
    }
}

// MARK: - Space key

/// Toggles playback with Space whenever no text input has keyboard focus.
/// Uses a local event monitor because the AppKit text view consumes key events before SwiftUI sees them,
/// and SwiftUI's `onKeyPress` needs the view itself to hold focus.
struct SpaceKeyMonitor: NSViewRepresentable {
    let onSpace: () -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onSpace = onSpace
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onSpace = onSpace
    }

    final class MonitorView: NSView {
        var onSpace: (() -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.keyCode == 49, // Space
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]).isEmpty,
                      !event.isARepeat,
                      !(window.firstResponder is NSText),
                      window.attachedSheet == nil
                else { return event }
                return self.onSpace?() == true ? nil : event
            }
        }

        override func removeFromSuperview() {
            removeMonitor()
            super.removeFromSuperview()
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        private func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
