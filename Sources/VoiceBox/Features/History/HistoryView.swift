import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Searchable list of everything the user generated (speech) or transcribed.
struct HistoryView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var history: HistoryStore
    @EnvironmentObject private var player: AudioPlayer

    @State private var filter: HistoryFilter = .all
    @State private var query = ""
    @State private var selection = Set<UUID>()
    @State private var confirmClear = false
    @State private var audioBytes: Int64 = 0
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .navigationTitle("History")
        .searchable(text: $query, placement: .toolbar, prompt: "Search history")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("Clear History", systemImage: "trash")
                }
                .help("Delete all history items and their audio")
                .disabled(history.entries.isEmpty)
            }
        }
        .confirmationDialog(clearDialogTitle, isPresented: $confirmClear, titleVisibility: .visible) {
            if let kind = filter.kind, history.entries(of: kind).count != history.entries.count {
                Button("Clear \(filter.title) Only", role: .destructive) { clear(kind: kind) }
            }
            Button("Clear All History", role: .destructive) { clear(kind: nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deleted items and their audio files can't be recovered.")
        }
        .overlay(alignment: .bottom) { toastView }
        .task(id: history.entries.count) { await recomputeAudioBytes() }
        .onChange(of: history.entries) {
            // Drop selections that no longer exist.
            let ids = Set(history.entries.map(\.id))
            selection = selection.intersection(ids)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: 2) {
                Text("History")
                    .font(Theme.Typography.largeTitle)
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            Spacer(minLength: Theme.Spacing.lg)
            Picker("Filter", selection: $filter) {
                ForEach(HistoryFilter.allCases) { f in
                    Text(f.title).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Show all items, only generated speech, or only transcripts")
        }
        .padding(.horizontal, Theme.Spacing.screen)
        .padding(.top, Theme.Spacing.lg)
        .padding(.bottom, Theme.Spacing.md)
    }

    private var summary: String {
        let total = history.entries.count
        guard total > 0 else { return "Your generated speech and transcripts appear here" }
        let speech = history.entries(of: .tts).count
        let transcripts = total - speech
        var parts = ["\(speech) \(speech == 1 ? "speech clip" : "speech clips")",
                     "\(transcripts) \(transcripts == 1 ? "transcript" : "transcripts")"]
        if audioBytes > 0 { parts.append("\(formatBytes(audioBytes)) of audio") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if history.entries.isEmpty {
            EmptyStateView(
                symbol: "clock.arrow.circlepath",
                title: "No history yet",
                message: "Speech you generate and audio you transcribe is saved here so you can replay, copy or export it later.",
                actionTitle: "Start Speaking"
            ) {
                app.selectedSection = .speak
            }
        } else if filteredEntries.isEmpty {
            EmptyStateView(
                symbol: "magnifyingglass",
                title: query.isEmpty ? "No \(filter.title.lowercased()) yet" : "No results",
                message: query.isEmpty
                    ? "Nothing matches this filter yet."
                    : "No items match “\(query)”. Try a different word or filter.",
                actionTitle: query.isEmpty ? "Show All" : "Clear Search"
            ) {
                withAnimation(Theme.Animation.quick) {
                    if query.isEmpty { filter = .all } else { query = "" }
                }
            }
        } else {
            list
        }
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(groups) { group in
                Section {
                    ForEach(group.entries) { entry in
                        HistoryRow(
                            entry: entry,
                            modelName: modelName(for: entry.modelID),
                            dateStyle: group.dateStyle,
                            onPlay: { togglePlayback(entry) },
                            onCopy: { copy(entry) }
                        )
                        .tag(entry.id)
                        .listRowSeparator(.visible)
                    }
                } header: {
                    Text(group.title)
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: UUID.self) { ids in
            contextMenu(for: ids)
        } primaryAction: { ids in
            if ids.count == 1, let entry = ids.first.flatMap(history.entry(id:)) { togglePlayback(entry) }
        }
        .onDeleteCommand { delete(ids: selection) }
        .onKeyPress(.space) {
            if selection.count == 1, let entry = selection.first.flatMap(history.entry(id:)), entry.audioExists {
                togglePlayback(entry)
                return .handled
            }
            if player.hasAudio {
                player.togglePlayPause()
                return .handled
            }
            return .ignored
        }
        .animation(Theme.Animation.standard, value: filteredEntries.map(\.id))
    }

    @ViewBuilder
    private func contextMenu(for ids: Set<UUID>) -> some View {
        let entries = history.entries.filter { ids.contains($0.id) }
        if entries.count == 1, let entry = entries.first {
            if entry.audioExists {
                Button(player.isCurrent(entry.audioURL) && player.isPlaying ? "Pause" : "Play") {
                    togglePlayback(entry)
                }
                Divider()
            }
            Button(entry.kind == .stt ? "Copy Transcript" : "Copy Text") { copy(entry) }
            if entry.audioExists {
                Button("Show in Finder") { reveal(entry) }
                Button("Export Audio…") { exportAudio(entry) }
            }
            if entry.kind == .stt {
                Button("Export Transcript…") { exportText(entry) }
            }
            Divider()
            Button("Delete", role: .destructive) { delete(ids: [entry.id]) }
        } else if entries.count > 1 {
            Button("Copy \(entries.count) Items") { copy(entries) }
            if entries.contains(where: \.audioExists) {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(entries.filter(\.audioExists).compactMap(\.audioURL))
                }
            }
            Divider()
            Button("Delete \(entries.count) Items", role: .destructive) { delete(ids: ids) }
        }
    }

    // MARK: - Toast

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Label(toast, systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .padding(.horizontal, Theme.Spacing.lg)
                .padding(.vertical, Theme.Spacing.sm)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.Colors.subtleStroke))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                .padding(.bottom, Theme.Spacing.xl)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(Theme.Animation.standard) { toast = message }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Animation.standard) { toast = nil }
        }
    }

    // MARK: - Data

    private var filteredEntries: [HistoryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return history.entries.filter { entry in
            if let kind = filter.kind, entry.kind != kind { return false }
            guard !needle.isEmpty else { return true }
            return entry.text.localizedCaseInsensitiveContains(needle)
                || entry.modelID.localizedCaseInsensitiveContains(needle)
                || modelName(for: entry.modelID).localizedCaseInsensitiveContains(needle)
                || (entry.voice?.localizedCaseInsensitiveContains(needle) ?? false)
        }
    }

    private var groups: [HistoryGroup] {
        HistoryGroup.group(filteredEntries)
    }

    private func modelName(for id: String) -> String {
        app.model(id: id)?.name ?? id.split(separator: "/").last.map(String.init) ?? id
    }

    private var clearDialogTitle: String {
        "Clear history?"
    }

    private func recomputeAudioBytes() async {
        let paths = history.entries.compactMap(\.audioPath)
        let total = await Task.detached(priority: .utility) {
            paths.reduce(Int64(0)) { sum, path in
                let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64
                return sum + (size ?? 0)
            }
        }.value
        audioBytes = total
    }

    // MARK: - Actions

    private func togglePlayback(_ entry: HistoryEntry) {
        guard let url = entry.audioURL, entry.audioExists else {
            app.lastError = "The audio file for this item is no longer available."
            return
        }
        if player.isCurrent(url) {
            player.togglePlayPause()
        } else {
            player.play(url)
            if !player.isCurrent(url) {
                app.lastError = "Couldn't play this audio file."
            }
        }
    }

    private func copy(_ entry: HistoryEntry) {
        copy([entry])
    }

    private func copy(_ entries: [HistoryEntry]) {
        let text = entries.map(\.text).joined(separator: "\n\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showToast(entries.count == 1 ? "Copied to clipboard" : "Copied \(entries.count) items")
    }

    private func reveal(_ entry: HistoryEntry) {
        guard let url = entry.audioURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func exportAudio(_ entry: HistoryEntry) {
        guard let source = entry.audioURL, entry.audioExists else { return }
        let ext = source.pathExtension.isEmpty ? "wav" : source.pathExtension
        let panel = NSSavePanel()
        panel.title = "Export Audio"
        panel.nameFieldStringValue = "\(Self.suggestedFileName(for: entry)).\(ext)"
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.copyItem(at: source, to: destination)
            showToast("Exported \(destination.lastPathComponent)")
        } catch {
            app.report(error, context: "Couldn't export audio")
        }
    }

    private func exportText(_ entry: HistoryEntry) {
        let panel = NSSavePanel()
        panel.title = "Export Transcript"
        panel.nameFieldStringValue = "\(Self.suggestedFileName(for: entry)).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try entry.text.write(to: destination, atomically: true, encoding: .utf8)
            showToast("Exported \(destination.lastPathComponent)")
        } catch {
            app.report(error, context: "Couldn't export transcript")
        }
    }

    private func delete(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        stopPlaybackIfNeeded(for: ids)
        withAnimation(Theme.Animation.standard) {
            history.delete(ids: ids)
            selection.subtract(ids)
        }
    }

    private func clear(kind: HistoryKind?) {
        let ids = Set(history.entries.filter { kind == nil || $0.kind == kind }.map(\.id))
        stopPlaybackIfNeeded(for: ids)
        withAnimation(Theme.Animation.standard) {
            history.clear(kind: kind)
            selection.removeAll()
        }
    }

    private func stopPlaybackIfNeeded(for ids: Set<UUID>) {
        let affected = history.entries.filter { ids.contains($0.id) }
        if affected.contains(where: { player.isCurrent($0.audioURL) }) { player.stop() }
    }

    /// "2026-10-23 Hello world this is" — filesystem-safe, short.
    static func suggestedFileName(for entry: HistoryEntry) -> String {
        let date = entry.createdAt.formatted(.iso8601.year().month().day())
        let words = entry.text
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .prefix(6)
            .joined(separator: " ")
        let base = words.isEmpty ? (entry.kind == .tts ? "Speech" : "Transcript") : words
        return "\(date) \(base)"
    }
}

// MARK: - Filter

private enum HistoryFilter: String, CaseIterable, Identifiable {
    case all, speech, transcripts

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .speech: return "Speech"
        case .transcripts: return "Transcripts"
        }
    }

    var kind: HistoryKind? {
        switch self {
        case .all: return nil
        case .speech: return .tts
        case .transcripts: return .stt
        }
    }
}

// MARK: - Date grouping

private struct HistoryGroup: Identifiable {
    enum DateStyle { case time, dayAndTime, full }

    let id: String
    let title: String
    let dateStyle: DateStyle
    var entries: [HistoryEntry]

    /// Groups newest-first entries into Today / Yesterday / Previous 7 Days / month buckets.
    static func group(_ entries: [HistoryEntry], now: Date = Date(), calendar: Calendar = .current) -> [HistoryGroup] {
        var result: [HistoryGroup] = []
        for entry in entries {
            let (id, title, style) = bucket(for: entry.createdAt, now: now, calendar: calendar)
            if let last = result.indices.last, result[last].id == id {
                result[last].entries.append(entry)
            } else if let index = result.firstIndex(where: { $0.id == id }) {
                result[index].entries.append(entry)
            } else {
                result.append(HistoryGroup(id: id, title: title, dateStyle: style, entries: [entry]))
            }
        }
        return result
    }

    private static func bucket(for date: Date, now: Date, calendar: Calendar) -> (String, String, DateStyle) {
        if calendar.isDateInToday(date) { return ("today", "Today", .time) }
        if calendar.isDateInYesterday(date) { return ("yesterday", "Yesterday", .time) }
        let startOfToday = calendar.startOfDay(for: now)
        if let weekAgo = calendar.date(byAdding: .day, value: -7, to: startOfToday), date >= weekAgo {
            return ("week", "Previous 7 Days", .dayAndTime)
        }
        let comps = calendar.dateComponents([.year, .month], from: date)
        let id = "m-\(comps.year ?? 0)-\(comps.month ?? 0)"
        let sameYear = calendar.component(.year, from: now) == comps.year
        let title = date.formatted(sameYear ? .dateTime.month(.wide) : .dateTime.month(.wide).year())
        return (id, title, .full)
    }
}

// MARK: - Row

private struct HistoryRow: View {
    let entry: HistoryEntry
    let modelName: String
    let dateStyle: HistoryGroup.DateStyle
    let onPlay: () -> Void
    let onCopy: () -> Void

    @EnvironmentObject private var player: AudioPlayer
    @State private var isHovering = false

    private var tint: Color { entry.kind == .tts ? Theme.Colors.tts : Theme.Colors.stt }
    private var isCurrent: Bool { player.isCurrent(entry.audioURL) }
    private var isPlaying: Bool { isCurrent && player.isPlaying }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            kindIcon
            VStack(alignment: .leading, spacing: Theme.Spacing.xs + 2) {
                Text(entry.text.isEmpty ? "No text" : entry.text)
                    .font(Theme.Typography.body)
                    .foregroundStyle(entry.text.isEmpty ? .secondary : .primary)
                    .lineLimit(isCurrent ? 4 : 2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isCurrent {
                    playbackStrip
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                metadata
            }
            trailingControls
        }
        .padding(.vertical, Theme.Spacing.sm)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(Theme.Animation.quick) { isHovering = hovering }
        }
        .animation(Theme.Animation.standard, value: isCurrent)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.kind.label): \(entry.text)")
    }

    private var kindIcon: some View {
        Image(systemName: entry.kind.symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.sm + 1, style: .continuous).fill(tint.opacity(0.12)))
            .padding(.top, 1)
            .help(entry.kind.label)
    }

    private var playbackStrip: some View {
        HStack(spacing: Theme.Spacing.sm) {
            WaveformView(samples: player.samples, progress: player.progress, activeColor: tint,
                         barWidth: 2, spacing: 2) { fraction in
                player.seek(toProgress: fraction)
            }
            .frame(height: 24)
            Text("\(Format.duration(player.currentTime)) / \(Format.duration(player.duration))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    private var metadata: some View {
        HStack(spacing: Theme.Spacing.xs + 2) {
            Text(modelName)
                .help(entry.modelID)
            if let voice = entry.voice, !voice.isEmpty {
                dot
                Label(voice, systemImage: "person.wave.2")
                    .labelStyle(CompactLabelStyle())
            }
            if let language = entry.language, !language.isEmpty {
                dot
                Text(language.uppercased())
            }
            if let speed = entry.speed, abs(speed - 1) > 0.001 {
                dot
                Text(String(format: "%.2g×", speed))
            }
            dot
            Text(dateText)
                .help(entry.createdAt.formatted(date: .complete, time: .shortened))
            if let duration = entry.duration, duration > 0 {
                dot
                Text(Format.duration(duration))
                    .monospacedDigit()
            }
            if entry.audioPath != nil && !entry.audioExists {
                dot
                Label("Audio missing", systemImage: "exclamationmark.triangle")
                    .labelStyle(CompactLabelStyle())
                    .foregroundStyle(Theme.Colors.warning)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var dot: some View {
        Text("·").foregroundStyle(.tertiary)
    }

    private var dateText: String {
        switch dateStyle {
        case .time:
            return entry.createdAt.formatted(date: .omitted, time: .shortened)
        case .dayAndTime:
            return entry.createdAt.formatted(.dateTime.weekday(.wide).hour().minute())
        case .full:
            return entry.createdAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
    }

    private var trailingControls: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help("Copy text")
            .opacity(isHovering ? 1 : 0)
            .accessibilityLabel("Copy text")

            if entry.audioExists {
                PlayPauseButton(isPlaying: isPlaying, size: 28, action: onPlay)
            } else {
                Image(systemName: "speaker.slash")
                    .foregroundStyle(.tertiary)
                    .frame(width: 28, height: 28)
                    .help(entry.audioPath == nil ? "No audio saved" : "Audio file is missing")
            }
        }
        .padding(.top, 1)
    }
}

/// Icon + title with tight spacing, for dense metadata rows.
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}
