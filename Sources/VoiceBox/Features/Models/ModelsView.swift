import SwiftUI

/// Model manager: installed models, curated recommendations and a Hugging Face browser.
struct ModelsView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager
    @ObservedObject private var browser = ModelCatalogBrowser.shared

    @AppStorage("models.selectedTask") private var task: ModelTask = .tts

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                header
                if app.isBackendReady {
                    InstalledModelsSection(task: task)
                    RecommendedModelsSection(task: task)
                    CatalogSection(task: task, browser: browser)
                } else {
                    engineUnavailable
                }
            }
            .padding(Theme.Spacing.screen)
            .frame(maxWidth: Theme.Layout.contentMaxWidth + 120)
            .frame(maxWidth: .infinity)
            .animation(Theme.Animation.standard, value: task)
        }
        .navigationTitle("Models")
        .task(id: TaskKey(task: task, ready: app.isBackendReady)) {
            guard app.isBackendReady else { return }
            browser.reload(task: task, app: app)
            if app.curatedModels.isEmpty { await app.refreshModels() }
            if app.storage == nil { await app.refreshStorage() }
        }
    }

    private struct TaskKey: Hashable { let task: ModelTask; let ready: Bool }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Models").font(Theme.Typography.largeTitle)
                Text("Download, manage and choose the models VoiceBox runs on this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Theme.Spacing.lg)
            Picker("Task", selection: $task) {
                Text("Text to Speech").tag(ModelTask.tts)
                Text("Speech to Text").tag(ModelTask.stt)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Button {
                Task {
                    await app.refreshAll()
                    browser.reload(task: task, app: app, force: true)
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(app.isRefreshing ? 360 : 0))
                    .animation(app.isRefreshing ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default,
                               value: app.isRefreshing)
            }
            .buttonStyle(.borderless)
            .disabled(!app.isBackendReady || app.isRefreshing)
            .help("Refresh models")
            .keyboardShortcut("r", modifiers: [.command, .option])
        }
    }

    // MARK: Engine not running

    private var engineUnavailable: some View {
        VStack(spacing: Theme.Spacing.lg) {
            if app.backendStatus.isBusy {
                ProgressView().controlSize(.large)
                Text("Starting the engine…").font(Theme.Typography.title)
                Text("Models will appear as soon as the local engine is ready.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                EmptyStateView(symbol: "bolt.horizontal.circle",
                               title: "Engine isn't running",
                               message: "Start the local engine to browse, download and manage models.",
                               actionTitle: backend.isInstalled ? "Start Engine" : nil,
                               action: backend.isInstalled ? { Task { await backend.restart() } } : nil)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }
}

extension ModelTask {
    var symbol: String { self == .tts ? "waveform" : "text.bubble" }
    var tint: Color { self == .tts ? Theme.Colors.tts : Theme.Colors.stt }
}

// MARK: - Installed

private struct InstalledModelsSection: View {
    @EnvironmentObject private var app: AppState
    let task: ModelTask

    @State private var pendingRemoval: ModelInfo?
    @State private var removing: Set<String> = []

    private var models: [ModelInfo] {
        app.installedModels
            .filter { $0.task == task }
            .sorted { lhs, rhs in
                if app.isTaskDefault(lhs) != app.isTaskDefault(rhs) { return app.isTaskDefault(lhs) }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    private var defaultSuggestion: ModelInfo? {
        app.curatedModels.first { $0.task == task && $0.isRecommended }
            ?? app.curatedModels.first { $0.task == task }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            SectionHeader("Installed", subtitle: storageSummary) {
                if let dir = app.storage?.cacheDir {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .help(dir)
                }
            }

            if models.isEmpty {
                emptyState
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
                        if index > 0 { Divider().padding(.leading, 56) }
                        InstalledModelRow(model: model,
                                          sizeBytes: size(of: model),
                                          isRemoving: removing.contains(model.id),
                                          onRemove: { pendingRemoval = model })
                    }
                }
                .padding(.vertical, Theme.Spacing.xs)
                .cardStyle(padding: 0)
            }
        }
        .confirmationDialog(pendingRemoval.map { "Remove \($0.name)?" } ?? "Remove model?",
                            isPresented: Binding(get: { pendingRemoval != nil },
                                                 set: { if !$0 { pendingRemoval = nil } }),
                            titleVisibility: .visible,
                            presenting: pendingRemoval) { model in
            Button("Remove \(Format.bytes(size(of: model)))", role: .destructive) { remove(model) }
            Button("Cancel", role: .cancel) {}
        } message: { model in
            Text("The model files will be deleted from this Mac. You can download \(model.name) again at any time.")
        }
    }

    private var storageSummary: String? {
        guard let storage = app.storage else { return nil }
        var parts = ["\(Format.bytes(storage.totalBytes)) used by models"]
        if let free = storage.diskFreeBytes { parts.append("\(Format.bytes(free)) free on disk") }
        return parts.joined(separator: " · ")
    }

    private func size(of model: ModelInfo) -> Int64? {
        app.storage?.models.first { $0.id == model.id }?.sizeBytes ?? model.sizeBytes
    }

    private func remove(_ model: ModelInfo) {
        removing.insert(model.id)
        Task {
            await app.delete(model)
            removing.remove(model.id)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        HStack(spacing: Theme.Spacing.lg) {
            Image(systemName: task.symbol)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text("No \(task.shortName) model installed")
                    .font(.headline)
                Text(task == .tts
                     ? "Download a voice model to start generating speech."
                     : "Download a Whisper model to start transcribing audio.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let suggestion = defaultSuggestion {
                if let job = app.isDownloading(suggestion.id) {
                    ModelDownloadIndicator(job: job) { app.cancelDownload(job) }
                } else {
                    Button {
                        app.download(suggestion)
                    } label: {
                        Label("Download \(suggestion.name)", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.primary)
                    .help(suggestion.sizeBytes.map { "About \(Format.bytes($0))" } ?? "")
                }
            }
        }
        .cardStyle()
    }
}

private struct InstalledModelRow: View {
    @EnvironmentObject private var app: AppState
    let model: ModelInfo
    let sizeBytes: Int64?
    let isRemoving: Bool
    let onRemove: () -> Void

    @State private var isHovering = false

    private var isDefault: Bool { app.isTaskDefault(model) }

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            ModelIcon(task: model.task, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Theme.Spacing.xs + 2) {
                    Text(model.name).font(.body.weight(.medium)).lineLimit(1)
                    if isDefault {
                        ModelBadge("Default", systemImage: "checkmark", style: .success)
                    }
                    if !model.supported {
                        ModelBadge("Unsupported", style: .warning)
                            .help(model.unsupportedReason ?? "This model can't run in VoiceBox.")
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.md)
            Text(Format.bytes(sizeBytes))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            if !isDefault && model.supported {
                Button("Use") { app.makeTaskDefault(model) }
                    .buttonStyle(ModelGetButtonStyle())
                    .help("Make \(model.name) the default \(model.task.shortName) model")
            }
            actionsMenu
            if isRemoving {
                ProgressView().controlSize(.small).frame(width: 22)
            } else {
                Button(action: onRemove) {
                    Image(systemName: "trash")
                        .foregroundStyle(isHovering ? Theme.Colors.danger : .secondary)
                }
                .buttonStyle(.borderless)
                .frame(width: 22)
                .help("Remove \(model.name) from this Mac")
                .accessibilityLabel("Remove \(model.name)")
            }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.sm + 2)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .background(isHovering ? Theme.Colors.subtleFill : .clear)
        .opacity(isRemoving ? 0.5 : 1)
        .contextMenu {
            if !isDefault && model.supported {
                Button("Set as Default") { app.makeTaskDefault(model) }
            }
            if let url = model.huggingFaceURL {
                Button("Open on Hugging Face") { NSWorkspace.shared.open(url) }
            }
            Button("Copy Model ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.id, forType: .string)
            }
            Divider()
            Button("Remove…", role: .destructive, action: onRemove)
        }
    }

    private var subtitle: String {
        var parts = [model.id]
        if let engine = model.engine { parts.append(engine) }
        if let langs = model.languages, !langs.isEmpty { parts.append(languageSummary(langs)) }
        return parts.joined(separator: " · ")
    }

    private var actionsMenu: some View {
        Menu {
            if let url = model.huggingFaceURL {
                Button("Open on Hugging Face") { NSWorkspace.shared.open(url) }
            }
            Button("Copy Model ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.id, forType: .string)
            }
            Button("Unload from Memory") {
                Task { try? await app.api.unload(modelID: model.id) }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.secondary)
        .help("More")
    }
}

// MARK: - Recommended

private struct RecommendedModelsSection: View {
    @EnvironmentObject private var app: AppState
    let task: ModelTask

    private var models: [ModelInfo] {
        app.curatedModels
            .filter { $0.task == task }
            .sorted { ($0.isRecommended ? 0 : 1) < ($1.isRecommended ? 0 : 1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            SectionHeader("Recommended",
                          subtitle: task == .tts
                            ? "Hand-picked voices that work great out of the box."
                            : "Whisper models from tiny and fast to large and accurate.")
            if models.isEmpty {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Loading recommendations…").foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(.vertical, Theme.Spacing.md)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: Theme.Spacing.md)],
                          spacing: Theme.Spacing.md) {
                    ForEach(models) { model in
                        RecommendedModelCard(model: model)
                    }
                }
            }
        }
    }
}

private struct RecommendedModelCard: View {
    let model: ModelInfo
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(alignment: .top, spacing: Theme.Spacing.md) {
                ModelIcon(task: model.task, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: Theme.Spacing.xs + 2) {
                        Text(model.name).font(.headline).lineLimit(1)
                        if model.isRecommended {
                            ModelBadge("Recommended", systemImage: "star.fill", style: .accent)
                        }
                    }
                    Text(model.author ?? model.id)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            Text(model.description ?? " ")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2, reservesSpace: true)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack(alignment: .center, spacing: Theme.Spacing.sm) {
                metaLine
                Spacer(minLength: Theme.Spacing.sm)
                ModelActionControl(model: model, context: .card)
            }
            .frame(minHeight: 30)
        }
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .fill(.background.secondary)
                .shadow(color: .black.opacity(isHovering ? 0.08 : 0), radius: 8, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Colors.subtleStroke)
        )
        .onHover { hovering in withAnimation(Theme.Animation.quick) { isHovering = hovering } }
        .contextMenu {
            if let url = model.huggingFaceURL {
                Button("Open on Hugging Face") { NSWorkspace.shared.open(url) }
            }
        }
    }

    private var metaLine: some View {
        HStack(spacing: Theme.Spacing.sm) {
            if let size = model.sizeBytes {
                Label(Format.bytes(size), systemImage: "internaldrive")
            }
            if let langs = model.languages, !langs.isEmpty {
                Label(languageSummary(langs), systemImage: "globe")
                    .help(langs.joined(separator: ", "))
            }
        }
        .labelStyle(CompactLabelStyle())
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

// MARK: - Browse Hugging Face

private struct CatalogSection: View {
    @EnvironmentObject private var app: AppState
    let task: ModelTask
    @ObservedObject var browser: ModelCatalogBrowser

    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            SectionHeader("Browse Hugging Face",
                          subtitle: "Search thousands of \(task == .tts ? "text-to-speech" : "speech recognition") models on the Hub.")
            controls
            if browser.isOffline {
                InlineBanner(kind: .warning,
                             message: "You appear to be offline. Showing recommended and installed models only.",
                             actionTitle: "Retry") {
                    browser.reload(task: task, app: app, force: true)
                }
            }
            if let error = browser.errorMessage {
                InlineBanner(kind: .error, message: error, actionTitle: "Try Again") {
                    browser.reload(task: task, app: app, force: true)
                }
            }
            results
        }
        .onChange(of: browser.search) { browser.reload(task: task, app: app, debounce: true) }
        .onChange(of: browser.sort) { browser.reload(task: task, app: app) }
        .onChange(of: browser.supportedOnly) { browser.reload(task: task, app: app) }
    }

    private var controls: some View {
        HStack(spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.xs + 2) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(task == .tts ? "Search models, e.g. “mms-tts”, “bark”" : "Search models, e.g. “whisper”",
                          text: $browser.search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { browser.reload(task: task, app: app) }
                    .onExitCommand { browser.clearSearch(); searchFocused = false }
                if browser.isLoading {
                    ProgressView().controlSize(.mini)
                } else if !browser.search.isEmpty {
                    Button { browser.clearSearch() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, Theme.Spacing.sm + 2)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous).fill(Theme.Colors.subtleFill))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    .strokeBorder(searchFocused ? Color.accentColor.opacity(0.6) : Theme.Colors.subtleStroke)
            )
            .background {
                // ⌘F focuses the search field.
                Button("") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .accessibilityHidden(true)
            }

            Menu {
                Picker("Sort by", selection: $browser.sort) {
                    ForEach(ModelCatalogBrowser.Sort.allCases) { sort in
                        Label(sort.title, systemImage: sort.symbol).tag(sort)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label(browser.sort.shortTitle, systemImage: "arrow.up.arrow.down")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Sort results")

            Toggle("Supported only", isOn: $browser.supportedOnly)
                .toggleStyle(.switch)
                .controlSize(.small)
                .fixedSize()
                .help("Only show models VoiceBox can run")
        }
    }

    @ViewBuilder
    private var results: some View {
        let models = browser.shownQuery?.task == task ? browser.results : []
        if models.isEmpty {
            Group {
                if browser.isLoading || browser.shownQuery?.task != task {
                    HStack(spacing: Theme.Spacing.sm) {
                        ProgressView().controlSize(.small)
                        Text("Searching the Hub…").foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .frame(maxWidth: .infinity, minHeight: 120)
                } else if browser.errorMessage == nil {
                    VStack(spacing: Theme.Spacing.sm) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text(browser.trimmedSearch.isEmpty ? "No models found" : "No results for “\(browser.trimmedSearch)”")
                            .font(.headline)
                        Text(browser.supportedOnly
                             ? "Try a different search, or turn off “Supported only” to see every model."
                             : "Try a different search term.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if browser.supportedOnly {
                            Button("Show All Models") { browser.supportedOnly = false }
                                .buttonStyle(.secondary)
                                .padding(.top, Theme.Spacing.xs)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 160)
                }
            }
        } else {
            VStack(spacing: 0) {
                ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
                    if index > 0 { Divider().padding(.leading, 56) }
                    CatalogModelRow(model: model)
                }
                if browser.canLoadMore || (browser.isLoading && !models.isEmpty) {
                    Divider()
                    Button {
                        browser.loadMore(task: task, app: app)
                    } label: {
                        HStack(spacing: Theme.Spacing.sm) {
                            if browser.isLoading { ProgressView().controlSize(.small) }
                            Text(browser.isLoading ? "Loading…" : "Show More")
                        }
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .disabled(browser.isLoading)
                }
            }
            .padding(.vertical, Theme.Spacing.xs)
            .cardStyle(padding: 0)
            .opacity(browser.isLoading ? 0.6 : 1)
            .animation(Theme.Animation.quick, value: browser.isLoading)
        }
    }
}

private struct CatalogModelRow: View {
    let model: ModelInfo
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            ModelIcon(task: model.task, size: 32, dimmed: !model.supported)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Theme.Spacing.xs + 2) {
                    Text(displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if model.isCurated {
                        ModelBadge("Recommended", systemImage: "star.fill", style: .accent)
                    }
                    if model.supported, let engine = model.engine {
                        ModelBadge(engine, style: .neutral)
                            .help("Runs with the \(engine) engine")
                    } else if !model.supported {
                        ModelBadge("Unsupported", systemImage: "nosign", style: .warning)
                            .help(model.unsupportedReason ?? "This model can't run in VoiceBox yet.")
                    }
                }
                HStack(spacing: Theme.Spacing.md) {
                    if let author = model.author {
                        Label(author, systemImage: "person")
                    }
                    if let downloads = model.downloads {
                        Label(Format.compactNumber(downloads), systemImage: "arrow.down.circle")
                            .help("\(downloads.formatted()) downloads")
                    }
                    if let likes = model.likes {
                        Label(Format.compactNumber(likes), systemImage: "heart")
                            .help("\(likes.formatted()) likes")
                    }
                    if let size = model.sizeBytes {
                        Label(Format.bytes(size), systemImage: "internaldrive")
                    }
                    if !model.supported, let reason = model.unsupportedReason {
                        Text(reason).lineLimit(1).truncationMode(.tail).help(reason)
                    }
                }
                .labelStyle(CompactLabelStyle())
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.md)
            if let url = model.huggingFaceURL {
                Link(destination: url) {
                    Image(systemName: "arrow.up.right.square")
                        .foregroundStyle(isHovering ? Color.accentColor : .secondary)
                }
                .buttonStyle(.borderless)
                .help("Open \(model.id) on huggingface.co")
                .accessibilityLabel("Open on Hugging Face")
            }
            ModelActionControl(model: model, context: .row)
                .frame(minWidth: 60, alignment: .trailing)
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.sm + 2)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .background(isHovering ? Theme.Colors.subtleFill : .clear)
        .help(model.description ?? model.id)
        .contextMenu {
            if let url = model.huggingFaceURL {
                Button("Open on Hugging Face") { NSWorkspace.shared.open(url) }
            }
            Button("Copy Model ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.id, forType: .string)
            }
        }
    }

    /// Repo name without the owner (shown separately).
    private var displayName: String {
        if model.name != model.id { return model.name }
        return model.id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? model.id
    }
}

// MARK: - Shared bits

/// Rounded tinted tile with the task symbol.
private struct ModelIcon: View {
    let task: ModelTask
    var size: CGFloat = 36
    var dimmed = false

    var body: some View {
        let color = dimmed ? Color.secondary : task.tint
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(LinearGradient(colors: [color.opacity(0.22), color.opacity(0.12)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: task.symbol)
                    .font(.system(size: size * 0.44, weight: .medium))
                    .foregroundStyle(color)
            )
            .accessibilityHidden(true)
    }
}

/// Icon + title with tight spacing, for metadata lines.
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// "English" / "English +3" / "12 languages".
private func languageSummary(_ codes: [String]) -> String {
    guard let first = codes.first else { return "" }
    if codes.count > 4 { return "\(codes.count) languages" }
    let name = Locale.current.localizedString(forLanguageCode: first) ?? first
    return codes.count == 1 ? name : "\(name) +\(codes.count - 1)"
}
