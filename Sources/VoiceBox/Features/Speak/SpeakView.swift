import AppKit
import SwiftUI

/// Primary screen: type or drop text, pick a model/voice/speed, generate and play speech.
struct SpeakView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var history: HistoryStore
    @ObservedObject private var session = SpeakSession.shared

    @State private var editorFocused = false
    @State private var dropTargeted = false
    @State private var focusTrigger = 0
    @State private var showModelPicker = false
    @State private var showVoicePicker = false
    @State private var showLanguagePicker = false

    private var selectedModel: ModelInfo? { app.selectedTTSModel }
    private var selectedModelInstalled: Bool { selectedModel.map { app.isInstalled($0.id) } ?? false }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                header
                statusBanner
                editorCard
                controlRow
                if let error = session.error {
                    InlineBanner(kind: .error, message: error.message,
                                 actionTitle: error.suggestsModels ? "Open Models" : "Dismiss") {
                        if error.suggestsModels { app.selectedSection = .models }
                        session.error = nil
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if let latest = session.latest {
                    SpeakResultCard(generation: latest,
                                    isRegenerating: session.phase.isBusy,
                                    canRegenerate: !session.phase.isBusy && app.isBackendReady,
                                    onRegenerate: { session.regenerate(app: app, history: history, player: player) })
                        .id(latest.id)
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                }
            }
            .padding(Theme.Spacing.screen)
            .frame(maxWidth: Theme.Layout.contentMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .background {
            // Clicking empty space ends text editing so Space controls playback.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
        }
        .animation(Theme.Animation.standard, value: session.latest?.id)
        .animation(Theme.Animation.standard, value: session.error)
        .navigationTitle("Speak")
        .onReceive(NotificationCenter.default.publisher(for: .voiceBoxPrimaryAction)) { _ in
            guard app.selectedSection == .speak else { return }
            generate()
        }
        .background(SpaceKeyMonitor { handleSpace() })
        .task(id: voiceTaskKey) {
            guard app.isBackendReady, let model = selectedModel, selectedModelInstalled else { return }
            await session.loadVoicesIfNeeded(modelID: model.id, api: app.api)
        }
        .onChange(of: app.backendStatus) { _, status in
            if status != .ready { session.resetWarmModels() }
        }
        .onAppear {
            if session.text.isEmpty { focusTrigger += 1 }
        }
    }

    private var voiceTaskKey: String {
        "\(selectedModel?.id ?? "")|\(app.isBackendReady)|\(selectedModelInstalled)"
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Speak").font(Theme.Typography.largeTitle)
                Text("Turn text into natural speech, entirely on this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !app.isBackendReady {
                StatusPill(status: app.backendStatus)
            }
        }
    }

    // MARK: - Status banners

    @ViewBuilder
    private var statusBanner: some View {
        switch app.backendStatus {
        case .ready:
            if app.hasLoadedInstalledModels && app.installedTTSModels.isEmpty && !app.curatedModels.isEmpty {
                NoModelCard()
            }
        case .starting:
            InlineBanner(kind: .info, message: "Starting the speech engine… This takes a few seconds.")
        case .stopped:
            InlineBanner(kind: .warning, message: "The speech engine is stopped.", actionTitle: "Start Engine") {
                backend.startIfNeeded()
            }
        case .failed(let message):
            InlineBanner(kind: .error, message: "The speech engine failed to start: \(message.components(separatedBy: "\n").first ?? message)",
                         actionTitle: "Retry") {
                Task { await backend.restart() }
            }
        case .notInstalled, .installing:
            EmptyView()
        }
    }

    // MARK: - Editor

    private var editorCard: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                SpeechTextEditor(text: $session.text, isFocused: $editorFocused,
                                 isDropTargeted: $dropTargeted, focusTrigger: focusTrigger)
                if session.text.isEmpty {
                    placeholder
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .frame(minHeight: 200, idealHeight: 260, maxHeight: 420)

            if session.text.isEmpty {
                sampleChips
                    .padding(.horizontal, SpeechTextEditor.insets.width)
                    .padding(.bottom, Theme.Spacing.md)
                    .transition(.opacity)
            }

            Divider().opacity(0.6)
            editorFooter
        }
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .fill(.background.secondary)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(borderColor, lineWidth: dropTargeted || editorFocused ? 1.5 : 1)
        )
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .fill(Color.accentColor.opacity(0.06))
                    .overlay {
                        Label("Drop to insert text", systemImage: "doc.text")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, Theme.Spacing.md)
                            .padding(.vertical, Theme.Spacing.sm)
                            .background(Capsule().fill(.regularMaterial))
                    }
                    .allowsHitTesting(false)
            }
        }
        .animation(Theme.Animation.quick, value: dropTargeted)
        .animation(Theme.Animation.quick, value: editorFocused)
        .animation(Theme.Animation.standard, value: session.text.isEmpty)
    }

    private var borderColor: Color {
        if session.isOverLimit { return Theme.Colors.danger.opacity(0.7) }
        if dropTargeted || editorFocused { return Color.accentColor.opacity(0.55) }
        return Theme.Colors.subtleStroke
    }

    private var placeholder: some View {
        Text("Type or paste something to say, or drop a text file here…")
            .font(Theme.Typography.editor)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, SpeechTextEditor.insets.width)
            .padding(.vertical, SpeechTextEditor.insets.height)
    }

    private var sampleChips: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text("Try a sample")
                .font(.caption)
                .foregroundStyle(.tertiary)
            // Wraps onto a second line in narrow windows instead of clipping.
            ChipFlowLayout(spacing: Theme.Spacing.sm) {
                ForEach(SpeakSamples.all) { sample in
                    Button {
                        session.text = sample.text
                        focusTrigger += 1
                    } label: {
                        Label(sample.title, systemImage: sample.symbol)
                            .font(.callout)
                    }
                    .buttonStyle(ChipButtonStyle())
                    .help(sample.text)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var editorFooter: some View {
        HStack(spacing: Theme.Spacing.md) {
            Text(characterCountText)
                .foregroundStyle(session.isOverLimit ? Theme.Colors.danger : .secondary)
                .help("Up to \(SpeakSession.maxCharacters.formatted()) characters per generation")
            if session.estimatedDuration > 0 {
                Label("~\(Format.duration(max(session.estimatedDuration, 1)))", systemImage: "clock")
                    .foregroundStyle(.secondary)
                    .help("Estimated length of the spoken audio")
            }
            Spacer()
            Button {
                if let string = NSPasteboard.general.string(forType: .string) {
                    session.text = session.text.isEmpty ? string : session.text + "\n" + string
                    focusTrigger += 1
                }
            } label: {
                Label("Paste", systemImage: "doc.on.clipboard")
            }
            .help("Paste from clipboard")
            Button {
                session.text = ""
                focusTrigger += 1
            } label: {
                Label("Clear", systemImage: "xmark.circle")
            }
            .disabled(session.text.isEmpty)
            .help("Clear text")
        }
        .font(.caption.monospacedDigit())
        .labelStyle(.titleAndIcon)
        .buttonStyle(.borderless)
        .padding(.horizontal, SpeechTextEditor.insets.width)
        .padding(.vertical, Theme.Spacing.sm)
    }

    private var characterCountText: String {
        let count = session.characterCount
        let noun = count == 1 ? "character" : "characters"
        if session.isOverLimit {
            return "\(count.formatted()) / \(SpeakSession.maxCharacters.formatted()) \(noun)"
        }
        return "\(count.formatted()) \(noun)"
    }

    // MARK: - Controls

    private var controlRow: some View {
        // One row when there's room; otherwise pickers on top and speed + Generate below.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.sm) {
                pickers
                SpeedControl(speed: $session.speed)
                Spacer(minLength: Theme.Spacing.sm)
                generateButton
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                HStack(spacing: Theme.Spacing.sm) { pickers }
                HStack(spacing: Theme.Spacing.sm) {
                    SpeedControl(speed: $session.speed)
                    Spacer(minLength: Theme.Spacing.sm)
                    generateButton
                }
            }
        }
    }

    @ViewBuilder
    private var pickers: some View {
        modelControl
        voiceControl
        languageControl
    }

    @ViewBuilder
    private var modelControl: some View {
        let installed = app.installedTTSModels
        if installed.isEmpty && !app.hasLoadedInstalledModels {
            // Model list not fetched yet (engine starting or stopped): don't claim nothing is installed.
            PillLabel(systemImage: "cpu", title: app.backendStatus.isBusy || app.isBackendReady ? "Loading models…" : "Model",
                      isLoading: app.backendStatus.isBusy || app.isBackendReady, showsChevron: false)
                .help("The model list appears once the engine is running.")
        } else if installed.isEmpty {
            Button {
                app.selectedSection = .models
            } label: {
                PillLabel(systemImage: "square.stack.3d.up", title: "Get a Model",
                          subtitle: nil, showsChevron: false)
            }
            .buttonStyle(.plain)
            .help("No speech model installed. Open the Models screen to download one.")
        } else {
            PillPopoverButton(systemImage: "cpu",
                              title: selectedModelInstalled ? (selectedModel?.name ?? "Model") : "Choose Model",
                              subtitle: selectedModelInstalled && session.isWarm(selectedModel?.id ?? "") ? "Loaded" : nil,
                              help: "Speech model",
                              isPresented: $showModelPicker) {
                ModelPickerList(models: installed,
                                selectedID: app.selectedTTSModelID,
                                warmIDs: Set(installed.map(\.id).filter(session.isWarm)),
                                onSelect: { model in
                                    app.selectedTTSModelID = model.id
                                    showModelPicker = false
                                },
                                onManage: {
                                    showModelPicker = false
                                    app.selectedSection = .models
                                })
            }
        }
    }

    @ViewBuilder
    private var voiceControl: some View {
        if let model = selectedModel, selectedModelInstalled {
            let voices = session.voices(for: model.id)
            if !voices.isEmpty {
                let selected = session.selectedVoice(for: model.id)
                PillPopoverButton(systemImage: "person.wave.2",
                                  title: selected?.name ?? "Voice",
                                  subtitle: selected.map { LanguageNames.display($0.language) },
                                  help: "Voice (\(voices.count) available)",
                                  isPresented: $showVoicePicker) {
                    VoicePickerList(voices: voices,
                                    selectedID: selected?.id,
                                    defaultID: session.voicesByModel[model.id]?.default,
                                    onSelect: { voice in
                                        session.selectVoice(voice, for: model.id)
                                        showVoicePicker = false
                                    })
                }
            } else if session.loadingVoices.contains(model.id) && model.supportsVoices {
                PillLabel(systemImage: "person.wave.2", title: "Voices…", isLoading: true, showsChevron: false)
            } else if session.voiceLoadFailures.contains(model.id) {
                Button {
                    Task { await session.loadVoicesIfNeeded(modelID: model.id, api: app.api, force: true) }
                } label: {
                    PillLabel(systemImage: "exclamationmark.triangle", title: "Retry Voices", showsChevron: false)
                }
                .buttonStyle(.plain)
                .help("Couldn't load the voice list. Click to try again.")
            }
        }
    }

    @ViewBuilder
    private var languageControl: some View {
        let options = session.languageOptions(for: selectedModel)
        if let model = selectedModel, selectedModelInstalled, !options.isEmpty {
            let current = session.language(for: model)
            PillPopoverButton(systemImage: "globe",
                              title: current.map(LanguageNames.display) ?? "Auto",
                              help: "Language",
                              isPresented: $showLanguagePicker) {
                LanguagePickerList(languages: options, selected: current) { lang in
                    session.languageByModel[model.id] = lang
                    showLanguagePicker = false
                }
            }
        }
    }

    private var generateButton: some View {
        HStack(spacing: Theme.Spacing.xs) {
            if session.phase.isBusy {
                Button {
                    session.cancel()
                } label: {
                    Image(systemName: "stop.fill")
                }
                .buttonStyle(.secondary)
                .keyboardShortcut(.cancelAction)
                .help("Stop waiting for this generation (Esc)")
                .transition(.opacity.combined(with: .scale))
            }
            Button {
                generate()
            } label: {
                HStack(spacing: 6) {
                    if !session.phase.isBusy {
                        Image(systemName: "waveform")
                    }
                    Text(session.phase.title)
                    if session.phase.isBusy, let start = session.phaseStartedAt {
                        TimelineView(.periodic(from: start, by: 1)) { context in
                            let elapsed = Int(context.date.timeIntervalSince(start))
                            if elapsed >= 2 {
                                Text("\(elapsed)s")
                                    .monospacedDigit()
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                        }
                    }
                }
                .frame(minWidth: 112)
            }
            .buttonStyle(.primary(isLoading: session.phase.isBusy))
            .disabled(!session.canGenerate(app: app))
            .help(generateHelp)
        }
        .animation(Theme.Animation.quick, value: session.phase)
    }

    private var generateHelp: String {
        if !app.isBackendReady { return "Waiting for the speech engine" }
        if !selectedModelInstalled { return "Download a speech model first" }
        if session.trimmedText.isEmpty { return "Enter some text to speak" }
        if session.isOverLimit { return "Text is too long" }
        if session.phase == .loadingModel {
            return "Loading the model into memory. This happens once per session."
        }
        return "Generate speech (⌘↩)"
    }

    // MARK: - Actions

    private func generate() {
        guard session.canGenerate(app: app) else {
            if app.isBackendReady, !selectedModelInstalled, !session.phase.isBusy {
                session.error = .init(message: "Download a speech model to start generating.", suggestsModels: true)
            }
            return
        }
        NSApp.keyWindow?.makeFirstResponder(nil)
        session.generate(app: app, history: history, player: player)
    }

    /// Returns true when the key press was handled.
    private func handleSpace() -> Bool {
        guard let latest = session.latest else { return false }
        player.toggle(latest.result.audioURL)
        return true
    }
}

// MARK: - No model installed

/// One-click setup when no TTS model is installed: download the recommended model.
private struct NoModelCard: View {
    @EnvironmentObject private var app: AppState

    private var recommended: ModelInfo? {
        app.model(id: AppSettings.defaultTTSModel)
            ?? app.curatedModels.first { $0.task == .tts && $0.isRecommended }
    }

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Color.accentColor)
                    .symbolRenderingMode(.hierarchical)
                VStack(alignment: .leading, spacing: 3) {
                    Text("No speech model installed")
                        .font(.headline)
                    if let model = recommended {
                        Text("\(model.name) is fast, natural and offers dozens of voices. \(sizeText(model))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Download a text-to-speech model to get started.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if let model = recommended, let job = app.isDownloading(model.id) {
                        DownloadProgressView(job: job) { app.cancelDownload(job) }
                            .frame(maxWidth: 320)
                            .padding(.top, Theme.Spacing.xs)
                    }
                }
                Spacer(minLength: Theme.Spacing.md)
                VStack(alignment: .trailing, spacing: Theme.Spacing.xs) {
                    if let model = recommended, app.isDownloading(model.id) == nil {
                        Button {
                            app.download(model)
                        } label: {
                            Label("Download \(model.name)", systemImage: "arrow.down")
                        }
                        .buttonStyle(.primary)
                    }
                    Button("Browse Models") { app.selectedSection = .models }
                        .buttonStyle(.link)
                        .font(.callout)
                }
            }
        }
    }

    private func sizeText(_ model: ModelInfo) -> String {
        guard let size = model.sizeBytes else { return "" }
        return "About \(Format.bytes(size))."
    }
}

// MARK: - Samples

struct SpeakSample: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let text: String
}

enum SpeakSamples {
    static let all: [SpeakSample] = [
        SpeakSample(id: "greeting", title: "Greeting", symbol: "hand.wave",
                    text: "Hello! Welcome to VoiceBox. Everything you hear is generated right here on your Mac, with no internet connection required."),
        SpeakSample(id: "story", title: "Story", symbol: "book",
                    text: "Once upon a time, in a quiet village by the sea, there lived an old lighthouse keeper who knew every star by name. Each night he climbed the winding stairs, lit the great lamp, and waited for the ships to come home."),
        SpeakSample(id: "news", title: "Announcement", symbol: "megaphone",
                    text: "Good morning, everyone. Today's weather will be mostly sunny with a high of twenty-two degrees. Don't forget: the team meeting has moved to three o'clock this afternoon."),
        SpeakSample(id: "tongue", title: "Tongue Twister", symbol: "quote.bubble",
                    text: "She sells seashells by the seashore, and the shells she sells are surely seashells."),
    ]
}

/// Left-aligned flow layout: places children in rows, wrapping when the width runs out.
private struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews: subviews, maxWidth: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews: subviews, maxWidth: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                                      proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(subviews: Subviews, maxWidth: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > maxWidth, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

/// Small rounded chip for sample prompts.
private struct ChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ChipBody(configuration: configuration)
    }

    private struct ChipBody: View {
        let configuration: Configuration
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(Color.primary.opacity(configuration.isPressed ? 0.12 : (isHovering ? 0.08 : 0.05)))
                )
                .overlay(Capsule().strokeBorder(Theme.Colors.subtleStroke))
                .foregroundStyle(.secondary)
                .contentShape(Capsule())
                .onHover { isHovering = $0 }
                .animation(Theme.Animation.quick, value: isHovering)
        }
    }
}

// MARK: - Space key

/// Toggles playback with Space whenever no text input has keyboard focus.
/// Uses a local event monitor because the AppKit text view consumes key events before SwiftUI sees them,
/// and SwiftUI's `onKeyPress` needs the view itself to hold focus.
private struct SpaceKeyMonitor: NSViewRepresentable {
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
