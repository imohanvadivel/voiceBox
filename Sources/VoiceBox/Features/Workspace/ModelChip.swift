import AppKit
import SwiftUI

/// LM Studio-style model selector: `[⏏] model-name ⌄` with a loading bar underneath.
///
/// - Nothing loaded: an accent "Select a model to load" prompt.
/// - Downloading a picked model: its name with a progress bar along the bottom edge.
/// - Loading: the name with an animated bar along the bottom edge.
/// - Loaded: an eject button that unloads the model from memory.
/// Picking a model from the popover selects it for the task and loads it into memory,
/// downloading it first when needed.
struct ModelChip: View {
    @EnvironmentObject private var app: AppState
    let task: ModelTask
    var disabled = false

    @State private var showPicker = false
    @State private var isHovering = false

    private var selectedID: String { app.selectedModelID(for: task) }
    private var selected: ModelInfo? { app.model(id: selectedID) }
    private var isLoading: Bool { app.isLoadingModel(selectedID) }
    private var isLoaded: Bool { app.isLoaded(selectedID) && app.isInstalled(selectedID) }
    private var pendingJob: DownloadJob? { app.pendingDownload(for: task) }
    /// Released by the service after sitting idle; reloads on next use.
    private var isIdleUnloaded: Bool { !isLoaded && !isLoading && app.canReloadAfterIdle(selectedID) }
    private var pendingModel: ModelInfo? { pendingJob.flatMap { app.model(id: $0.modelId) } }

    var body: some View {
        HStack(spacing: 2) {
            if isLoaded && pendingJob == nil {
                Button {
                    app.eject(modelID: selectedID)
                } label: {
                    Image(systemName: "eject").font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.toolbarIcon(size: 20))
                .help("Unload \(selected?.name ?? "model") from memory")
                .accessibilityLabel("Unload model")
                .disabled(disabled)
            }
            Button {
                showPicker.toggle()
            } label: {
                HStack(spacing: 5) {
                    Text(title)
                        .font(Theme.Dense.uiMedium)
                        .foregroundStyle(isIdleUnloaded ? Theme.Surface.textSecondary
                                         : isActive ? Theme.Surface.textPrimary : Color.accentColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let job = pendingJob {
                        Text(job.status == .queued ? "Waiting…" : "\(Int(job.fractionCompleted * 100))%")
                            .font(Theme.Dense.digits)
                            .foregroundStyle(Theme.Surface.textSecondary)
                            .contentTransition(.numericText())
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Theme.Surface.textTertiary)
                }
                .padding(.horizontal, 6)
                .frame(height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(task == .tts ? "Speech model" : "Transcription model")
            .accessibilityValue(title)
            .popover(isPresented: $showPicker, arrowEdge: .bottom) {
                ModelPickerPopover(task: task) { showPicker = false }
            }
        }
        .padding(.horizontal, 2)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                .fill(isHovering || showPicker ? Theme.Surface.selection.opacity(0.7) : Theme.Surface.raised)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                .strokeBorder(Theme.Surface.hairlineStrong)
        )
        .overlay(alignment: .bottom) {
            Group {
                if let job = pendingJob {
                    ChipProgressBar(fraction: job.status == .queued ? nil : job.fractionCompleted)
                } else if isLoading {
                    ChipProgressBar(fraction: nil)
                }
            }
            .frame(height: 2)
            .padding(.horizontal, 4)
            .padding(.bottom, 1)
            .transition(.opacity)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous))
        .onHover { isHovering = $0 }
        .disabled(disabled)
        .animation(Theme.Animation.quick, value: isLoading)
        .animation(Theme.Animation.quick, value: isLoaded)
        .animation(Theme.Animation.quick, value: pendingJob?.id)
        .fixedSize()
    }

    private var isActive: Bool { isLoaded || isLoading || isIdleUnloaded || pendingJob != nil }

    private var title: String {
        if pendingJob != nil { return pendingModel?.name ?? "Downloading…" }
        if isLoading { return selected?.name ?? "Loading…" }
        if isLoaded || isIdleUnloaded, let selected { return selected.name }
        return "Select a model to load"
    }

    private var help: String {
        if let pendingJob {
            return "Downloading \(pendingModel?.name ?? pendingJob.modelId). It loads when the download finishes."
        }
        if isLoading { return "Loading \(selected?.name ?? "model") into memory…" }
        if isLoaded { return "\(selected?.name ?? "Model") is loaded. Click to switch models." }
        if isIdleUnloaded {
            return "\(selected?.name ?? "Model") was unloaded to save memory while idle. It loads again when you use it."
        }
        return "Choose a model to load"
    }
}

/// Thin bar along the chip's bottom edge: determinate for downloads, a sweeping segment while loading.
private struct ChipProgressBar: View {
    /// nil = indeterminate.
    let fraction: Double?

    var body: some View {
        if let fraction {
            GeometryReader { geo in
                Capsule().fill(Color.accentColor.opacity(0.18))
                    .overlay(alignment: .leading) {
                        Capsule().fill(Color.accentColor)
                            .frame(width: geo.size.width * CGFloat(min(max(fraction, 0), 1)))
                            .animation(.linear(duration: 0.45), value: fraction)
                    }
            }
            .accessibilityLabel("Downloading model")
            .accessibilityValue("\(Int(fraction * 100)) percent")
        } else {
            TimelineView(.animation) { context in
                GeometryReader { geo in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let phase = CGFloat(t.truncatingRemainder(dividingBy: 1.4) / 1.4)
                    let width = geo.size.width * 0.4
                    Capsule().fill(Color.accentColor.opacity(0.18))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.accentColor)
                                .frame(width: width)
                                .offset(x: -width + (geo.size.width + width) * phase)
                        }
                        .clipShape(Capsule())
                }
            }
            .accessibilityLabel("Loading model")
        }
    }
}

// MARK: - Picker popover

/// Downloaded and recommended models for a task, plus a link to browse more on Hugging Face.
struct ModelPickerPopover: View {
    @EnvironmentObject private var app: AppState
    let task: ModelTask
    let dismiss: () -> Void

    /// Downloaded models: loaded first, then by name.
    private var installed: [ModelInfo] {
        app.installedModels(for: task).sorted { a, b in
            let la = app.isLoaded(a.id), lb = app.isLoaded(b.id)
            if la != lb { return la }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// Recommended models not yet downloaded (the task's recommended model first).
    private var suggestions: [ModelInfo] {
        app.curatedModels.filter { $0.task == task && $0.supported && !app.isInstalled($0.id) }
            .sorted { ($0.isRecommended ? 0 : 1) < ($1.isRecommended ? 0 : 1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !app.isBackendReady {
                Text("Start the local LLM service to load a model.")
                    .font(Theme.Dense.ui)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .padding(.horizontal, Theme.Spacing.md)
                    .padding(.vertical, Theme.Spacing.md)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        if installed.isEmpty {
                            Text("No \(task == .tts ? "text-to-speech" : "speech-to-text") model downloaded yet. Pick one below to download and load it.")
                                .font(Theme.Dense.ui)
                                .foregroundStyle(Theme.Surface.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, Theme.Spacing.sm)
                                .padding(.vertical, Theme.Spacing.xs)
                        } else {
                            sectionHeader("Downloaded")
                            ForEach(installed) { model in row(model) }
                        }
                        if !suggestions.isEmpty {
                            sectionHeader("Recommended")
                                .padding(.top, installed.isEmpty ? 0 : Theme.Spacing.xs)
                            ForEach(suggestions) { model in row(model) }
                        }
                    }
                    .padding(Theme.Spacing.xs)
                }
                .frame(maxHeight: 340)
                .fixedSize(horizontal: false, vertical: true)
            }

            Hairline()
            Button {
                dismiss()
                app.modelBrowserTask = task
            } label: {
                Label("Browse other models…", systemImage: "magnifyingglass")
                    .foregroundStyle(app.isBackendReady ? Color.accentColor : Theme.Surface.textSecondary)
                    .padding(.horizontal, Theme.Spacing.sm)
                    .frame(height: Theme.Dense.rowHeight)
            }
            .buttonStyle(.row)
            .padding(Theme.Spacing.xs)
            .disabled(!app.isBackendReady)
        }
        .frame(width: 340)
        .background(Theme.Surface.raised)
    }

    private func sectionHeader(_ title: String) -> some View {
        DenseSectionHeader(title)
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.top, Theme.Spacing.xs)
            .padding(.bottom, 2)
    }

    private func row(_ model: ModelInfo) -> some View {
        ModelPickerRow(model: model, isSelected: app.isLoaded(model.id) && model.id == app.selectedModelID(for: task)) {
            app.use(model)
            dismiss()
        }
    }
}

/// One popover row: check mark for the loaded model, name, "org • languages • size", a trailing
/// state (loading spinner, download size, or download progress with cancel) and a ⋯ menu with the
/// model card on Hugging Face.
private struct ModelPickerRow: View {
    @EnvironmentObject private var app: AppState
    let model: ModelInfo
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    private var job: DownloadJob? { app.isDownloading(model.id) }
    private var installed: Bool { app.isInstalled(model.id) }

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Button {
                if job == nil { action() }
            } label: {
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                        .opacity(isSelected ? 1 : 0)
                        .frame(width: 12)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.name)
                            .font(Theme.Dense.uiMedium)
                            .foregroundStyle(installed ? Theme.Surface.textPrimary : Theme.Surface.textSecondary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(Theme.Dense.small)
                            .foregroundStyle(Theme.Surface.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Theme.Spacing.sm)
                    status
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            if let job {
                // Outside the row button so it stays clickable.
                Button { app.cancelDownload(job) } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.toolbarIcon(size: 20))
                .help("Cancel download")
                .accessibilityLabel("Cancel download")
            }
            // Outside the row button too, so opening it doesn't pick the model.
            Menu { moreItems } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(Theme.Surface.textSecondary)
            .help("More")
            .accessibilityLabel("More actions for \(model.name)")
        }
        .padding(.horizontal, Theme.Spacing.sm)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                .fill(isHovering && job == nil ? Theme.Surface.selection.opacity(0.55) : .clear)
        )
        .onHover { isHovering = $0 }
        .help(helpText)
    }

    @ViewBuilder
    private var moreItems: some View {
        if let url = model.huggingFaceURL {
            Button("View Model Card") { NSWorkspace.shared.open(url) }
                .help("Open the model's page on Hugging Face to read how to use it")
        }
        if installed {
            Button("Show in Finder") { ModelLocation.reveal(model.id, app: app) }
        }
        Divider()
        Button("Copy Model ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(model.id, forType: .string)
        }
    }

    @ViewBuilder
    private var status: some View {
        if let job {
            HStack(spacing: 6) {
                ProgressView(value: job.status == .queued ? nil : job.fractionCompleted)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .frame(width: 56)
                Text(job.status == .queued ? "Waiting" : "\(Int(job.fractionCompleted * 100))%")
                    .font(Theme.Dense.digits)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .frame(width: 34, alignment: .trailing)
            }
        } else if app.isLoadingModel(model.id) {
            ProgressView().controlSize(.mini)
        } else if !installed {
            Label(model.sizeBytes.map(Format.bytes) ?? "Download", systemImage: "arrow.down")
                .font(Theme.Dense.small)
                .foregroundStyle(Color.accentColor)
                .labelStyle(.titleAndIcon)
        } else if app.isLoaded(model.id) {
            Text("Loaded")
                .font(Theme.Dense.small)
                .foregroundStyle(Theme.Colors.success)
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let author = model.author { parts.append(author) }
        if let langs = model.languages, !langs.isEmpty {
            parts.append(langs.count > 3 ? "\(langs.count) languages" : langs.map(LanguageNames.short).joined(separator: ", "))
        }
        if installed, let size = model.sizeBytes { parts.append(Format.bytes(size)) }
        return parts.isEmpty ? model.id : parts.joined(separator: " • ")
    }

    private var helpText: String {
        if job != nil { return "Downloading \(model.name)…" }
        if !installed {
            return "Download \(model.name)\(model.sizeBytes.map { " (\(Format.bytes($0)))" } ?? "") and load it"
        }
        if app.isLoaded(model.id) { return "\(model.name) is loaded" }
        return "Load \(model.name) into memory"
    }
}
