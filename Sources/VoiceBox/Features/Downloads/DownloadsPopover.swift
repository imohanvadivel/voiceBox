import AppKit
import SwiftUI

// MARK: - Title-bar button

/// Title-bar download icon. While downloads run it shows a progress ring and the number of jobs;
/// click opens the Downloads popover.
struct DownloadsButton: View {
    @EnvironmentObject private var app: AppState
    @State private var showPopover = false

    private var active: [DownloadJob] { app.activeDownloads }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                ZStack {
                    if !active.isEmpty {
                        DownloadRing(fraction: DownloadsSummary.fraction(of: active))
                            .frame(width: 17, height: 17)
                    }
                    Image(systemName: "arrow.down")
                        .font(.system(size: active.isEmpty ? 12 : 8.5, weight: .semibold))
                }
                .frame(width: 18, height: 18)
                if !active.isEmpty {
                    Text("\(active.count)")
                        .font(Theme.Dense.digits)
                        .contentTransition(.numericText())
                }
            }
            .padding(.horizontal, active.isEmpty ? 0 : 4)
        }
        .buttonStyle(.toolbarIcon(isActive: showPopover))
        .foregroundStyle(active.isEmpty ? Theme.Surface.textSecondary : Color.accentColor)
        .help(help)
        .accessibilityLabel("Downloads")
        .accessibilityValue(active.isEmpty ? "" : "\(active.count) downloading, \(Int((DownloadsSummary.fraction(of: active) ?? 0) * 100)) percent")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            DownloadsPopover { showPopover = false }
                .environmentObject(app)
        }
        .animation(Theme.Animation.quick, value: active.count)
    }

    private var help: String {
        guard !active.isEmpty else { return "Downloads and downloaded models" }
        let names = active.map { app.model(id: $0.modelId)?.name ?? $0.modelId }
        return "Downloading \(names.joined(separator: ", "))"
    }
}

/// Thin circular progress around the title-bar arrow. `fraction` nil = waiting (dashed ring).
private struct DownloadRing: View {
    let fraction: Double?

    var body: some View {
        ZStack {
            Circle().stroke(Color.accentColor.opacity(0.22), lineWidth: 1.6)
            if let fraction {
                Circle()
                    .trim(from: 0, to: max(0.02, min(fraction, 1)))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.45), value: fraction)
            } else {
                Circle()
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.6, dash: [2, 3]))
            }
        }
    }
}

enum DownloadsSummary {
    /// Overall progress of several jobs, weighted by size when sizes are known; nil while all wait.
    static func fraction(of jobs: [DownloadJob]) -> Double? {
        let running = jobs.filter { $0.status == .downloading }
        guard !running.isEmpty else { return nil }
        let total = jobs.compactMap(\.totalBytes).reduce(0, +)
        if total > 0, jobs.allSatisfy({ $0.totalBytes != nil }) {
            let done = jobs.compactMap(\.downloadedBytes).reduce(0, +)
            return min(max(Double(done) / Double(total), 0), 1)
        }
        return jobs.map(\.fractionCompleted).reduce(0, +) / Double(jobs.count)
    }

    /// "123 MB of 330 MB · 42%", "123 MB · 42%" without a total, "Waiting…" while queued.
    static func progressText(_ job: DownloadJob) -> String {
        if job.status == .queued { return "Waiting…" }
        let percent = "\(Int((job.fractionCompleted * 100).rounded(.down)))%"
        switch (job.downloadedBytes, job.totalBytes) {
        case let (done?, total?) where total > 0: return "\(Format.bytes(done)) of \(Format.bytes(total)) · \(percent)"
        case let (done?, _): return "\(Format.bytes(done)) · \(percent)"
        default: return percent
        }
    }
}

// MARK: - Popover

/// LM Studio-style Downloads popover: active and failed downloads, then every downloaded model
/// with load / unload, Show in Finder and a ⋯ menu, plus disk usage and the models directory.
struct DownloadsPopover: View {
    @EnvironmentObject private var app: AppState
    let dismiss: () -> Void

    @State private var filter = ""
    /// Failed jobs the user dismissed from the list (this session only).
    @State private var dismissedJobIDs: Set<String> = []
    /// Model whose inline delete confirmation is showing.
    @State private var confirmingDelete: String?
    @FocusState private var filterFocused: Bool

    /// 520pt popover minus header, filter field and footer.
    private static let maxListHeight: CGFloat = 400

    private var query: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func matches(_ id: String) -> Bool {
        guard !query.isEmpty else { return true }
        let name = app.model(id: id)?.name ?? ""
        return id.localizedCaseInsensitiveContains(query) || name.localizedCaseInsensitiveContains(query)
    }

    /// Active jobs, then failed jobs for models still not downloaded (latest per model).
    private var jobs: [DownloadJob] {
        var seen: Set<String> = []
        var rows: [DownloadJob] = []
        for job in app.downloads.reversed() where !seen.contains(job.modelId) {
            seen.insert(job.modelId)
            if job.isActive || (job.status == .failed && !app.isInstalled(job.modelId) && !dismissedJobIDs.contains(job.id)) {
                rows.append(job)
            }
        }
        return rows.reversed().filter { matches($0.modelId) }
    }

    /// Downloaded models of both tasks: loaded first, then by task and name.
    private var installed: [ModelInfo] {
        app.installedModels.filter { matches($0.id) }.sorted { a, b in
            let la = app.isLoaded(a.id), lb = app.isLoaded(b.id)
            if la != lb { return la }
            if a.task != b.task { return a.task == .tts }
            return a.id.localizedCaseInsensitiveCompare(b.id) == .orderedAscending
        }
    }

    private var hasAnything: Bool {
        !app.installedModels.isEmpty || app.downloads.contains { $0.isActive || $0.status == .failed }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            TextField("Filter models", text: $filter, prompt: Text("Filter models…"))
                .textFieldStyle(.compact(systemImage: "line.3.horizontal.decrease"))
                .focused($filterFocused)
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.bottom, Theme.Spacing.sm)
            Hairline()
            list
            Hairline()
            footer
        }
        .frame(width: 420)
        .background(Theme.Surface.raised)
        .foregroundStyle(Theme.Surface.textPrimary)
        .task {
            // One-shot refresh when opened; live progress comes from AppState's job polling.
            guard app.isBackendReady else { return }
            await app.refreshDownloads()
            await app.refreshStorage()
        }
        // No animation when rows come or go (a download, the inline delete confirmation): the
        // popover window resizes at once, so animated content left a strip of bare popover showing.
    }

    // MARK: Header / footer

    private var header: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text("Downloads").font(.system(size: 14, weight: .semibold))
            Spacer()
            Button {
                dismiss()
                app.modelBrowserTask = app.selectedTask.modelTask
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.toolbarIcon)
            .disabled(!app.isBackendReady)
            .help(app.isBackendReady ? "Browse models on Hugging Face (⇧⌘M)" : "Start the local LLM service to browse models")
            .accessibilityLabel("Browse models")
            Button(action: dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.toolbarIcon)
            .help("Close")
            .accessibilityLabel("Close")
        }
        .padding(.leading, Theme.Spacing.md)
        .padding(.trailing, Theme.Spacing.sm)
        .padding(.vertical, Theme.Spacing.sm)
    }

    private var footer: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Text(app.storage.map { "Models use \(Format.bytes($0.totalBytes))" } ?? " ")
                .font(Theme.Dense.digits)
                .foregroundStyle(Theme.Surface.textSecondary)
                .help(app.storage?.diskFreeBytes.map { "\(Format.bytes($0)) free on disk" } ?? "")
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
            .font(Theme.Dense.ui)
            .foregroundStyle(Theme.Surface.textSecondary)
            .help("Open \((ModelLocation.directory(app: app).path as NSString).abbreviatingWithTildeInPath) in Finder")
        }
        .padding(.horizontal, Theme.Spacing.md)
        .frame(height: 34)
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if !hasAnything {
            emptyState(title: "No models downloaded yet",
                       detail: app.isBackendReady ? "Browse Hugging Face for a model to get started."
                                                  : "Start the local LLM service to download models.",
                       showsBrowse: app.isBackendReady)
        } else if jobs.isEmpty && installed.isEmpty {
            emptyState(title: "No models match “\(query)”", detail: "Try another name.", showsBrowse: false)
        } else {
            ScrollView {
                // A plain VStack, not a LazyVStack: the list is short, and a lazy stack only estimates
                // its height, so the fixed-size scroll view came out a few points short after a row
                // was added. The list then scrolled slightly and its rows slid under the edges.
                VStack(alignment: .leading, spacing: 0) {
                    if !jobs.isEmpty {
                        sectionHeader("Downloading")
                        ForEach(jobs) { job in
                            DownloadJobRow(job: job) { dismissedJobIDs.insert(job.id) }
                            if job.id != jobs.last?.id { Hairline().padding(.leading, 40) }
                        }
                    }
                    if !installed.isEmpty {
                        sectionHeader("Downloaded")
                        ForEach(installed) { model in
                            DownloadedModelRow(model: model,
                                               confirmingDelete: Binding(
                                                   get: { confirmingDelete == model.id },
                                                   set: { confirmingDelete = $0 ? model.id : nil }))
                            if model.id != installed.last?.id { Hairline().padding(.leading, 40) }
                        }
                    }
                }
                .padding(.bottom, Theme.Spacing.xs)
            }
            .scrollBounceBehavior(.basedOnSize)
            // Grows with its rows up to ~520pt for the whole popover, then scrolls.
            .frame(maxHeight: Self.maxListHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        DenseSectionHeader(title)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.top, Theme.Spacing.sm + 2)
            .padding(.bottom, Theme.Spacing.xs)
    }

    private func emptyState(title: String, detail: String, showsBrowse: Bool) -> some View {
        VStack(spacing: Theme.Spacing.sm) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Theme.Surface.textTertiary)
            Text(title).font(Theme.Dense.uiMedium)
            Text(detail)
                .font(Theme.Dense.small)
                .foregroundStyle(Theme.Surface.textSecondary)
                .multilineTextAlignment(.center)
            if showsBrowse {
                Button("Browse models") {
                    dismiss()
                    app.modelBrowserTask = app.selectedTask.modelTask
                }
                .buttonStyle(.compact)
                .padding(.top, Theme.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.xl + Theme.Spacing.sm)
        .padding(.horizontal, Theme.Spacing.lg)
    }
}

// MARK: - Rows

/// Leading 16pt task icon in a 40pt column, shared by both row kinds.
private struct RowIcon: View {
    let systemName: String
    var color: Color = Theme.Surface.textSecondary

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13))
            .foregroundStyle(color)
            .frame(width: 40)
            .accessibilityHidden(true)
    }
}

private func taskSymbol(_ task: ModelTask?) -> String {
    task == .stt ? "text.bubble" : "waveform"
}

/// Running, queued or failed download: name, thin progress bar, "123 MB of 330 MB · 42%", cancel;
/// or the error with Retry.
private struct DownloadJobRow: View {
    @EnvironmentObject private var app: AppState
    let job: DownloadJob
    let onDismiss: () -> Void

    private var model: ModelInfo? { app.model(id: job.modelId) }
    private var failed: Bool { job.status == .failed }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            RowIcon(systemName: failed ? "exclamationmark.triangle" : taskSymbol(model?.task),
                    color: failed ? Theme.Colors.warning : Theme.Surface.textSecondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(job.modelId)
                    .font(Theme.Dense.uiMedium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if failed {
                    Text(job.error ?? "Download failed")
                        .font(Theme.Dense.small)
                        .foregroundStyle(Theme.Colors.danger)
                        .lineLimit(2)
                        .textSelection(.enabled)
                } else {
                    ProgressView(value: job.status == .queued ? nil : job.fractionCompleted)
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                        .animation(.linear(duration: 0.45), value: job.fractionCompleted)
                    Text(DownloadsSummary.progressText(job))
                        .font(Theme.Dense.digits)
                        .foregroundStyle(Theme.Surface.textSecondary)
                        .contentTransition(.numericText())
                }
            }
            Spacer(minLength: Theme.Spacing.sm)
            if failed {
                Button("Retry") { app.download(modelID: job.modelId) }
                    .buttonStyle(.compact)
                    .controlSize(.small)
                    .disabled(!app.isBackendReady)
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.toolbarIcon)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss failed download of \(job.modelId)")
            } else {
                Button { app.cancelDownload(job) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.toolbarIcon)
                    .help("Cancel download")
                    .accessibilityLabel("Cancel download of \(job.modelId)")
            }
        }
        .padding(.trailing, Theme.Spacing.sm)
        .padding(.vertical, Theme.Spacing.sm)
        .accessibilityElement(children: .contain)
    }
}

/// Downloaded model: icon by task, "org/name", "Text to Speech • 355 MB • Loaded", then
/// ▶ load and use (⏏ unload when loaded), Show in Finder and a ⋯ menu. Delete confirms inline.
private struct DownloadedModelRow: View {
    @EnvironmentObject private var app: AppState
    let model: ModelInfo
    @Binding var confirmingDelete: Bool
    @State private var hovering = false
    @State private var deleting = false

    private var isLoaded: Bool { app.isLoaded(model.id) }
    private var isLoading: Bool { app.isLoadingModel(model.id) }
    private var size: Int64? {
        app.storage?.models.first { $0.id == model.id }?.sizeBytes ?? model.sizeBytes
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                RowIcon(systemName: taskSymbol(model.task), color: isLoaded ? Color.accentColor : Theme.Surface.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.id)
                        .font(Theme.Dense.uiMedium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(detail)
                        .font(Theme.Dense.small)
                        .foregroundStyle(Theme.Surface.textSecondary)
                        .lineLimit(1)
                }
                .help(model.unsupportedReason ?? model.description ?? model.id)
                Spacer(minLength: Theme.Spacing.sm)
                actions
            }
            .padding(.trailing, Theme.Spacing.sm)
            .padding(.vertical, 7)
            if confirmingDelete { deleteConfirmation }
        }
        .background(hovering ? Theme.Surface.selection.opacity(0.35) : .clear)
        .onHover { hovering = $0 }
        .contextMenu { menuItems }
    }

    private var detail: String {
        var parts = [model.task.displayName]
        if let size { parts.append(Format.bytes(size)) }
        if !model.supported { parts.append("Not supported") }
        if isLoading { parts.append("Loading…") } else if isLoaded { parts.append("Loaded") }
        return parts.joined(separator: " • ")
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 2) {
            if isLoading {
                ProgressView().controlSize(.mini).frame(width: 24, height: 24)
            } else if isLoaded {
                Button { app.eject(modelID: model.id) } label: { Image(systemName: "eject") }
                    .buttonStyle(.toolbarIcon)
                    .help("Unload \(model.name) from memory")
                    .accessibilityLabel("Unload \(model.name)")
            } else if model.supported {
                Button(action: use) { Image(systemName: "play") }
                    .buttonStyle(.toolbarIcon)
                    .disabled(!app.isBackendReady)
                    .help("Load \(model.name) and use it for \(model.task.displayName)")
                    .accessibilityLabel("Load and use \(model.name)")
            }
            Button { ModelLocation.reveal(model.id, app: app) } label: { Image(systemName: "folder") }
                .buttonStyle(.toolbarIcon)
                .help("Show in Finder")
                .accessibilityLabel("Show \(model.name) in Finder")
            Menu { menuItems } label: {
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
        .foregroundStyle(Theme.Surface.textSecondary)
    }

    @ViewBuilder
    private var menuItems: some View {
        if model.supported {
            Button("Use for \(model.task.displayName)", action: use)
                .disabled(!app.isBackendReady || isLoading || (isLoaded && app.isTaskDefault(model)))
        }
        if isLoaded {
            Button("Unload") { app.eject(modelID: model.id) }
        }
        Button("Show in Finder") { ModelLocation.reveal(model.id, app: app) }
        Divider()
        if let url = model.huggingFaceURL {
            Button("View Model Card") { NSWorkspace.shared.open(url) }
                .help("Open the model's page on Hugging Face to read how to use it")
        }
        Button("Copy Model ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(model.id, forType: .string)
        }
        Divider()
        Button("Delete…", role: .destructive) { confirmingDelete = true }
            .disabled(!app.isBackendReady)
    }

    private var deleteConfirmation: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Text("Delete \(model.name)\(size.map { " and free \(Format.bytes($0))" } ?? "")? You can download it again later.")
                .font(Theme.Dense.small)
                .foregroundStyle(Theme.Surface.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.Spacing.sm)
            Button("Cancel") { confirmingDelete = false }
                .buttonStyle(.compact)
                .controlSize(.small)
            Button("Delete") {
                deleting = true
                Task {
                    await app.delete(model)
                    deleting = false
                    confirmingDelete = false
                }
            }
            .buttonStyle(CompactButtonStyle(prominent: true, destructive: true))
            .controlSize(.small)
            .disabled(deleting)
        }
        .padding(.leading, 40)
        .padding(.trailing, Theme.Spacing.sm)
        .padding(.bottom, Theme.Spacing.sm)
    }

    /// Selects the model's task and loads it, so the workspace switches to it.
    private func use() {
        app.selectedTask = model.task == .tts ? .tts : .stt
        app.use(model)
    }
}
