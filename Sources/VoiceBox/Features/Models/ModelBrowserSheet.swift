import AppKit
import SwiftUI

/// "Browse other models" sheet: server-side search of Hugging Face for models this app can run.
///
/// Laid out like LM Studio's downloads list with native controls: the task segments, a search
/// field and sort menu, then a list of `org : Model Name` / `Kind • size` rows with Download / Use,
/// Show in Finder and a ⋯ menu. Pages load as the list scrolls (infinite scroll); only supported
/// models are listed (`supported_only=true`).
struct ModelBrowserSheet: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var browser = ModelCatalogBrowser.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State var task: ModelTask
    @FocusState private var searchFocused: Bool
    @State private var pendingDelete: ModelInfo?

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.Surface.canvas)
            Hairline()
            footer
        }
        .frame(width: 660, height: 580)
        .background(Theme.Surface.chrome)
        .foregroundStyle(Theme.Surface.textPrimary)
        .font(Theme.Dense.ui)
        .onAppear {
            browser.supportedOnly = true
            searchFocused = true
            reload()
        }
        .onChange(of: task) { reload() }
        .onChange(of: browser.search) { browser.reload(task: task, app: app, debounce: true) }
        .onChange(of: browser.sort) { reload() }
        .onChange(of: app.isBackendReady) { _, ready in if ready { reload(force: true) } }
        .confirmationDialog("Delete \(pendingDelete?.name ?? "model")?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible,
                            presenting: pendingDelete) { model in
            Button("Delete", role: .destructive) {
                Task { await app.delete(model) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { model in
            Text("This removes \(model.sizeBytes.map(Format.bytes) ?? "its files") from disk. You can download it again later.")
        }
    }

    private func reload(force: Bool = false) {
        browser.supportedOnly = true
        browser.reload(task: task, app: app, force: force)
    }

    /// Rows for the selected task (empty while the first page of a new task is loading).
    private var models: [ModelInfo] {
        browser.shownQuery?.task == task ? browser.results.filter(\.supported) : []
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm + 2) {
            HStack(spacing: Theme.Spacing.md) {
                Text("Browse models").font(Theme.Dense.title)
                TaskTabs(selection: $task, items: [(value: .tts, title: ModelTask.tts.displayName),
                                                   (value: .stt, title: ModelTask.stt.displayName)])
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.toolbarIcon)
                .keyboardShortcut(.cancelAction)
                .help("Close (Esc)")
                .accessibilityLabel("Close")
            }
            HStack(spacing: Theme.Spacing.sm) {
                TextField("Search Hugging Face", text: $browser.search,
                          prompt: Text("Search Hugging Face or paste a model ID or link"))
                    .textFieldStyle(.compact(systemImage: "magnifyingglass"))
                    .focused($searchFocused)
                    .onSubmit { browser.reload(task: task, app: app) }
                    .overlay(alignment: .trailing) {
                        if browser.isLoading {
                            ProgressView().controlSize(.mini).padding(.trailing, 6)
                        }
                    }
                Picker("Sort", selection: $browser.sort) {
                    ForEach(ModelCatalogBrowser.Sort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help("Sort results")
            }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.sm + 2)
    }

    // MARK: Results

    @ViewBuilder
    private var content: some View {
        if models.isEmpty {
            VStack(spacing: Theme.Spacing.md) {
                banners
                emptyState
            }
            .padding(Theme.Spacing.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                if browser.isOffline || browser.errorMessage != nil {
                    banners.listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                ForEach(models) { model in
                    BrowserModelRow(model: model,
                                    onUse: { dismiss() },
                                    onDelete: { pendingDelete = model })
                        .onAppear { browser.rowAppeared(model, app: app) }
                        .listRowInsets(EdgeInsets(top: 0, leading: Theme.Spacing.md, bottom: 0, trailing: Theme.Spacing.sm))
                        .listRowSeparatorTint(Theme.Surface.hairline)
                        .listRowBackground(Color.clear)
                }
                tailRow.listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .opacity(browser.isLoading ? 0.6 : 1)
            .animation(reduceMotion ? nil : Theme.Animation.quick, value: browser.isLoading)
        }
    }

    @ViewBuilder
    private var banners: some View {
        if browser.isOffline {
            InlineBanner(kind: .warning,
                         message: "Can't reach Hugging Face. Showing recommended and downloaded models only.",
                         actionTitle: "Retry") { reload(force: true) }
        } else if let error = browser.errorMessage {
            InlineBanner(kind: .error, message: error, actionTitle: "Try Again") { reload(force: true) }
        }
    }

    /// Spinner while the next page loads, a retry row if it failed, nothing at the end.
    @ViewBuilder
    private var tailRow: some View {
        if browser.isLoadingMore {
            HStack(spacing: Theme.Spacing.sm) {
                ProgressView().controlSize(.mini)
                Text("Loading more…").foregroundStyle(Theme.Surface.textSecondary)
            }
            .font(Theme.Dense.ui)
            .frame(maxWidth: .infinity, minHeight: Theme.Dense.rowHeight)
        } else if let error = browser.loadMoreError {
            HStack(spacing: Theme.Spacing.sm) {
                Text(error).foregroundStyle(Theme.Surface.textSecondary).lineLimit(1)
                Button("Retry") { browser.loadMore(app: app) }
                    .buttonStyle(.compact)
                    .controlSize(.small)
            }
            .font(Theme.Dense.ui)
            .frame(maxWidth: .infinity, minHeight: Theme.Dense.rowHeight)
        } else if browser.hasMore {
            // Reached the end before the prefetch fired (e.g. a short first page).
            Color.clear.frame(height: 1)
                .onAppear { browser.loadMore(app: app) }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !app.isBackendReady {
            Text("Start the local LLM service to browse models.").foregroundStyle(Theme.Surface.textSecondary)
        } else if browser.isLoading || browser.shownQuery?.task != task {
            HStack(spacing: Theme.Spacing.sm) {
                ProgressView().controlSize(.mini)
                Text("Searching Hugging Face…").foregroundStyle(Theme.Surface.textSecondary)
            }
        } else if let notice = browser.notice, browser.errorMessage == nil {
            VStack(spacing: Theme.Spacing.sm) {
                Text(browser.shownQuery?.search ?? "").font(Theme.Dense.uiMedium)
                Text(notice).foregroundStyle(Theme.Surface.textSecondary)
            }
            .multilineTextAlignment(.center)
        } else if browser.errorMessage == nil {
            VStack(spacing: Theme.Spacing.xs) {
                Text(browser.trimmedSearch.isEmpty ? "No models found"
                                                   : "No models match “\(browser.trimmedSearch)”")
                    .font(Theme.Dense.uiMedium)
                Text("Only models VoiceBox can run are listed. Try another name.")
                    .font(Theme.Dense.small).foregroundStyle(Theme.Surface.textSecondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text(countText)
                .font(Theme.Dense.digits)
                .foregroundStyle(Theme.Surface.textSecondary)
            Spacer()
            Button {
                let dir = ModelLocation.directory(app: app)
                AppPaths.ensureDirectory(dir)
                NSWorkspace.shared.open(dir)
            } label: {
                HStack(spacing: 3) {
                    Text("Open models directory")
                    Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
                }
            }
            .buttonStyle(.plain)
            .font(Theme.Dense.small)
            .foregroundStyle(Theme.Surface.textSecondary)
        }
        .padding(.horizontal, Theme.Spacing.md)
        .frame(height: Theme.Dense.statusBarHeight + 4)
    }

    private var countText: String {
        let count = models.count
        guard count > 0 else { return "Only models VoiceBox can run are shown." }
        let noun = count == 1 ? "model" : "models"
        return browser.hasMore ? "\(count)+ \(noun) VoiceBox can run, more load as you scroll"
                               : "\(count) \(noun) VoiceBox can run"
    }
}

// MARK: - Model location on disk

@MainActor
enum ModelLocation {
    /// The Hugging Face hub cache that holds `models--org--name` folders.
    static func directory(app: AppState) -> URL {
        app.storage?.cacheDir.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? AppPaths.hfCache.appendingPathComponent("hub", isDirectory: true)
    }

    /// Folder of one downloaded model, e.g. `<hub>/models--hexgrad--Kokoro-82M`.
    static func folder(for modelID: String, app: AppState) -> URL {
        directory(app: app).appendingPathComponent("models--" + modelID.replacingOccurrences(of: "/", with: "--"),
                                                   isDirectory: true)
    }

    /// Selects the model's folder in Finder, or opens the model directory if the folder isn't found.
    static func reveal(_ modelID: String, app: AppState) {
        let folder = folder(for: modelID, app: app)
        if FileManager.default.fileExists(atPath: folder.path) {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        } else {
            let dir = directory(app: app)
            AppPaths.ensureDirectory(dir)
            NSWorkspace.shared.open(dir)
        }
    }
}

// MARK: - Row

/// One result, LM Studio style: `[icon]  org : Model Name` / `Kind • size • ↓downloads`,
/// with Download (progress + cancel) or Use, Show in Finder, and a ⋯ menu.
private struct BrowserModelRow: View {
    @EnvironmentObject private var app: AppState
    let model: ModelInfo
    let onUse: () -> Void
    let onDelete: () -> Void

    private var installed: Bool { app.isInstalled(model.id) }
    private var job: DownloadJob? { app.isDownloading(model.id) }
    private var isLoadedForTask: Bool { app.isLoaded(model.id) && app.isTaskDefault(model) }

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: model.task == .tts ? "waveform" : "text.bubble")
                .font(.system(size: 13))
                .foregroundStyle(installed ? Color.accentColor : Theme.Surface.textSecondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if let author = model.author {
                        Text(author).foregroundStyle(Theme.Surface.textSecondary)
                        Text("/").foregroundStyle(Theme.Surface.textTertiary)
                    }
                    Text(displayName)
                    if model.isRecommended || model.isCurated {
                        ModelBadge("Recommended", style: .accent).padding(.leading, 2)
                    }
                }
                .font(Theme.Dense.uiMedium)
                .lineLimit(1)
                .truncationMode(.middle)
                Text(detail)
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.md)
            actions
        }
        .padding(.vertical, 7)
        .help(model.description ?? model.id)
        .contextMenu { moreMenuItems }
    }

    /// "Text to Speech • VITS • 330 MB • ↓ 12.3K • Downloaded"
    private var detail: String {
        var parts = [model.task.displayName]
        if let engine = model.engine { parts.append(Self.engineName(engine)) }
        if let size = model.sizeBytes { parts.append(Format.bytes(size)) }
        if let downloads = model.downloads { parts.append("↓ \(Format.compactNumber(downloads))") }
        if installed { parts.append(isLoadedForTask ? "Loaded" : "Downloaded") }
        return parts.joined(separator: " • ")
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: Theme.Spacing.xs) {
            if let job {
                ProgressView(value: job.status == .queued ? nil : job.fractionCompleted)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .frame(width: 90)
                Text(job.status == .queued ? "Waiting" : "\(Int(job.fractionCompleted * 100))%")
                    .font(Theme.Dense.digits)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .frame(width: 36, alignment: .trailing)
                Button { app.cancelDownload(job) } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.toolbarIcon)
                .help("Cancel download")
                .accessibilityLabel("Cancel download of \(model.name)")
            } else if installed {
                if app.isLoadingModel(model.id) {
                    ProgressView().controlSize(.mini)
                } else if isLoadedForTask {
                    Text("In use").font(Theme.Dense.small).foregroundStyle(Theme.Surface.textSecondary)
                } else {
                    Button("Use") { use() }
                        .buttonStyle(.compactProminent)
                        .controlSize(.small)
                        .help("Load \(model.name) into memory and use it")
                }
                Button { ModelLocation.reveal(model.id, app: app) } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.toolbarIcon)
                .help("Show in Finder")
                .accessibilityLabel("Show \(model.name) in Finder")
            } else {
                if let failed = app.latestJob(for: model.id), failed.status == .failed {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.Colors.warning)
                        .help("Last download failed: \(failed.error ?? "unknown error")")
                }
                Button(model.sizeBytes.map { "Download \(Format.bytes($0))" } ?? "Download") {
                    app.download(model)
                }
                .buttonStyle(.compact)
                .controlSize(.small)
                .disabled(!app.isBackendReady)
                .help("Download \(model.name)")
            }
            Menu {
                moreMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
            .accessibilityLabel("More actions for \(model.name)")
        }
    }

    @ViewBuilder
    private var moreMenuItems: some View {
        if installed {
            Button("Use \(model.name)", action: use)
                .disabled(isLoadedForTask || app.isLoadingModel(model.id))
            if app.isLoaded(model.id) {
                Button("Unload from Memory") { app.eject(modelID: model.id) }
            }
            Button("Show in Finder") { ModelLocation.reveal(model.id, app: app) }
        } else if let job {
            Button("Cancel Download") { app.cancelDownload(job) }
        } else {
            Button("Download") { app.download(model) }
                .disabled(!app.isBackendReady)
            Button("Download and Use", action: use)
                .disabled(!app.isBackendReady)
        }
        Divider()
        if let url = model.huggingFaceURL {
            Button("View Model Card") { NSWorkspace.shared.open(url) }
                .help("Open the model's page on Hugging Face to read how to use it")
        }
        Button("Copy Model ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(model.id, forType: .string)
        }
        if installed {
            Divider()
            Button("Delete…", role: .destructive, action: onDelete)
        }
    }

    /// Selects the model's task, then loads it (downloading first when needed) and closes the sheet.
    private func use() {
        app.selectedTask = model.task == .tts ? .tts : .stt
        app.use(model)
        onUse()
    }

    private var displayName: String {
        if model.name != model.id, !model.name.contains("/") { return model.name }
        return model.id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? model.id
    }

    /// Friendly family name for an engine id.
    static func engineName(_ engine: String) -> String {
        switch engine {
        case "kokoro": return "Kokoro"
        case "vits": return "VITS"
        case "speecht5": return "SpeechT5"
        case "bark": return "Bark"
        case "whisper": return "Whisper"
        case "transformers-tts": return "Experimental"
        case "transformers-asr": return "Transformers"
        default: return engine
        }
    }
}
