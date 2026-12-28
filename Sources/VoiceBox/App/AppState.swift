import Combine
import Foundation
import SwiftUI

/// The single-page workspace shows one task at a time, chosen from the picker at the top.
enum WorkspaceTask: String, CaseIterable, Identifiable, Hashable {
    case tts, stt

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tts: return "Text to Speech"
        case .stt: return "Speech to Text"
        }
    }

    var symbol: String {
        switch self {
        case .tts: return "waveform"
        case .stt: return "text.bubble"
        }
    }

    var modelTask: ModelTask { self == .tts ? .tts : .stt }

    /// ⌘1 / ⌘2
    var shortcut: KeyEquivalent { self == .tts ? "1" : "2" }

    static let storageKey = "workspace.task"
}

/// Central app state shared by all feature screens via `@EnvironmentObject`.
@MainActor
final class AppState: ObservableObject {
    // MARK: Dependencies
    let backend: BackendManager
    var api: APIClient { backend.api }

    // MARK: Published state
    /// Mirrors `backend.status`.
    @Published private(set) var backendStatus: BackendStatus
    @Published private(set) var installedModels: [ModelInfo] = []
    @Published private(set) var curatedModels: [ModelInfo] = []
    /// Download jobs from the backend (active + recently finished).
    @Published private(set) var downloads: [DownloadJob] = []
    @Published private(set) var storage: StorageInfo?
    @Published private(set) var isRefreshing = false
    /// True once the installed-model list has been fetched at least once. Screens use it to avoid
    /// flashing "no model installed" while the first refresh is still in flight.
    @Published private(set) var hasLoadedInstalledModels = false
    @Published private(set) var initialModelCheckFailed = false
    /// The task shown on the single-page workspace (persisted).
    @Published var selectedTask: WorkspaceTask {
        didSet {
            UserDefaults.standard.set(selectedTask.rawValue, forKey: WorkspaceTask.storageKey)
            if selectedTask != oldValue { reloadIfIdleUnloaded() }
        }
    }
    /// When non-nil, the "Browse models" sheet is shown for this task.
    @Published var modelBrowserTask: ModelTask?
    /// Model ids the service currently holds in memory (least- to most-recently used).
    @Published private(set) var loadedModelIDs: [String] = []
    /// Models being loaded into memory right now.
    @Published private(set) var loadingModelIDs: Set<String> = []
    /// Models the service unloaded on its own after sitting idle (see `MODEL_IDLE_UNLOAD_SECONDS` in
    /// the backend). They reload transparently, with the chip's loading bar, when their task is shown.
    @Published private(set) var idleUnloadedModelIDs: Set<String> = []
    /// Models the user unloaded (eject). They are never treated as idle-unloaded, so nothing reloads
    /// them behind the user's back, until the user loads or uses them again.
    var ejectedModelIDs: Set<String> { Set(ejections.keys) }
    /// Eject intent per model, with the `useToken` value at the time of the eject.
    private var ejections: [String: Int] = [:]
    /// Bumped by every eject. A generation or transcription captures it when it starts, so finishing a
    /// request that was already running when its model was ejected doesn't count as a later use.
    private(set) var useToken = 0
    /// Models picked in a model selector before they were downloaded: once their download
    /// completes they are selected for their task and loaded. Keyed by task, one per task.
    @Published private(set) var pendingLoadModelIDs: [ModelTask: String] = [:]
    /// User-facing error message; RootView shows it as an alert. Set to nil to dismiss.
    @Published var lastError: String?

    @Published var selectedTTSModelID: String {
        didSet { AppSettings.selectedTTSModel = selectedTTSModelID }
    }
    @Published var selectedSTTModelID: String {
        didSet { AppSettings.selectedSTTModel = selectedSTTModelID }
    }

    /// Models seen anywhere (catalog searches etc.), so `model(id:)` can resolve downloads started from the catalog.
    private var knownModels = BoundedCache<String, ModelInfo>(capacity: 512)
    private var pollTask: Task<Void, Never>?
    /// Bumped by every `/models/loaded` request and every local change to `loadedModelIDs`, so a
    /// response requested earlier can't overwrite newer state (e.g. restore a just-ejected model).
    private var loadedSnapshotVersion = 0
    /// Download jobs whose finish (refresh, auto-select, pending load, error) has been handled.
    private var handledJobIDs: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []

    init(backend: BackendManager) {
        AppSettings.registerDefaults()
        self.backend = backend
        self.backendStatus = backend.status
        self.selectedTTSModelID = AppSettings.selectedTTSModel
        self.selectedSTTModelID = AppSettings.selectedSTTModel
        self.selectedTask = UserDefaults.standard.string(forKey: WorkspaceTask.storageKey)
            .flatMap(WorkspaceTask.init(rawValue:)) ?? .tts

        backend.$status
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self else { return }
                let becameReady = status == .ready && self.backendStatus != .ready
                self.backendStatus = status
                if status != .ready {
                    self.loadedSnapshotVersion += 1
                    self.loadedModelIDs = []
                    self.ejections = [:]
                    self.loadingModelIDs = []
                    self.pendingLoadModelIDs = [:]
                    self.idleUnloadedModelIDs = []
                }
                if becameReady { Task { await self.refreshAll() } }
            }
            .store(in: &cancellables)
    }

    deinit { pollTask?.cancel() }

    convenience init() {
        self.init(backend: BackendManager())
    }

    // MARK: - Derived

    var isBackendReady: Bool { backendStatus == .ready }

    var installedTTSModels: [ModelInfo] { installedModels.filter { $0.task == .tts && $0.supported } }
    var installedSTTModels: [ModelInfo] { installedModels.filter { $0.task == .stt && $0.supported } }

    var selectedTTSModel: ModelInfo? { model(id: selectedTTSModelID) }
    var selectedSTTModel: ModelInfo? { model(id: selectedSTTModelID) }

    var activeDownloads: [DownloadJob] { downloads.filter(\.isActive) }

    func model(id: String) -> ModelInfo? {
        installedModels.first { $0.id == id }
            ?? curatedModels.first { $0.id == id }
            ?? knownModels[id]
    }

    func isInstalled(_ id: String) -> Bool {
        installedModels.contains { $0.id == id }
    }

    /// The active download job for a model, if any.
    func isDownloading(_ id: String) -> DownloadJob? {
        downloads.last { $0.modelId == id && $0.isActive }
    }

    /// Latest job (any status) for a model, e.g. to show a failure message.
    func latestJob(for id: String) -> DownloadJob? {
        downloads.last { $0.modelId == id }
    }

    /// Register catalog results so `model(id:)` can resolve them later.
    func remember(_ models: [ModelInfo]) {
        for m in models { knownModels[m.id] = m }
    }

    // MARK: - Refresh

    func refreshAll() async {
        guard isBackendReady else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        async let installed: Void = refreshInstalled()
        async let curated: Void = refreshCurated()
        async let jobs: Void = refreshDownloads()
        async let loaded: Void = refreshLoaded()
        _ = await (installed, curated, jobs, loaded)
        ensureValidSelections()
        await refreshStorage()
    }

    func refreshModels() async {
        guard isBackendReady else { return }
        async let installed: Void = refreshInstalled()
        async let curated: Void = refreshCurated()
        _ = await (installed, curated)
        ensureValidSelections()
    }

    func refreshInstalled() async {
        do {
            installedModels = try await api.installedModels()
            hasLoadedInstalledModels = true
        } catch {
            if !hasLoadedInstalledModels { initialModelCheckFailed = true }
            report(error, context: "Couldn't load installed models")
        }
    }

    func refreshCurated() async {
        do {
            curatedModels = try await api.curatedModels()
        } catch {
            report(error, context: "Couldn't load recommended models")
        }
    }

    func refreshStorage() async {
        storage = try? await api.storage()
    }

    func refreshDownloads() async {
        guard let jobs = try? await api.downloads() else { return }
        applyDownloads(jobs)
    }

    // MARK: - Loaded models (in memory)

    func isLoaded(_ id: String) -> Bool { loadedModelIDs.contains(id) }
    func isLoadingModel(_ id: String) -> Bool { loadingModelIDs.contains(id) }

    /// The selected model for a task, if the service currently holds it in memory.
    func loadedModel(for task: ModelTask) -> ModelInfo? {
        let id = task == .tts ? selectedTTSModelID : selectedSTTModelID
        return isLoaded(id) ? model(id: id) : nil
    }

    func selectedModelID(for task: ModelTask) -> String {
        task == .tts ? selectedTTSModelID : selectedSTTModelID
    }

    func installedModels(for task: ModelTask) -> [ModelInfo] {
        task == .tts ? installedTTSModels : installedSTTModels
    }

    func refreshLoaded() async {
        guard isBackendReady else { return }
        let version = beginLoadedSnapshot()
        guard let ids = try? await api.loadedModels() else { return }
        applyLoadedSnapshot(ids, version: version)
    }

    /// Starts a `/models/loaded` request; its response applies only if nothing newer happened since.
    func beginLoadedSnapshot() -> Int {
        loadedSnapshotVersion += 1
        return loadedSnapshotVersion
    }

    /// Applies the service's loaded list, dropping it if a newer request or a local change superseded it.
    func applyLoadedSnapshot(_ ids: [String], version: Int) {
        guard version == loadedSnapshotVersion else { return }
        let vanished = Self.idleUnloaded(local: loadedModelIDs, service: ids, loading: loadingModelIDs,
                                         ejected: ejectedModelIDs)
        idleUnloadedModelIDs.formUnion(vanished.filter(isInstalled))
        idleUnloadedModelIDs.subtract(ids)
        loadedModelIDs = ids
    }

    /// Loaded here but gone there, without an eject or delete from this app: the service released
    /// it after an idle period (or a restart of the model cache).
    static func idleUnloaded(local: [String], service: [String], loading: Set<String>, ejected: Set<String>) -> Set<String> {
        Set(local).subtracting(service).subtracting(loading).subtracting(ejected)
    }

    /// Local change to the loaded set; supersedes any `/models/loaded` response already in flight.
    private func setLoaded(_ id: String, _ loaded: Bool) {
        loadedSnapshotVersion += 1
        if !loaded {
            loadedModelIDs.removeAll { $0 == id }
        } else if !loadedModelIDs.contains(id) {
            loadedModelIDs.append(id)
        }
    }

    /// Call when the app becomes active: one request syncs the loaded state (no polling), then the
    /// current task's model is reloaded if the service unloaded it while idle.
    func syncLoadedModels() {
        guard isBackendReady else { return }
        Task {
            await refreshLoaded()
            reloadIfIdleUnloaded()
        }
    }

    /// Reloads the shown task's selected model if the service unloaded it while idle.
    func reloadIfIdleUnloaded() {
        let id = selectedModelID(for: selectedTask.modelTask)
        guard isBackendReady, idleUnloadedModelIDs.contains(id), isInstalled(id), !isLoaded(id) else { return }
        load(modelID: id)
    }

    /// Records that a model is in memory after a request that used it (generations load on demand).
    /// `token` is `useToken` from when the request started: if the user ejected the model while the
    /// request ran, the eject stands (the service unloads it once the request finishes).
    func noteLoaded(_ id: String, usedSince token: Int) {
        if let ejectedAt = ejections[id], ejectedAt > token { return }
        setLoaded(id, true)
        idleUnloadedModelIDs.remove(id)
        ejections[id] = nil
        Task { await refreshLoaded() }
    }

    /// Selects `model` for its task and loads it into memory. The previously selected model of the
    /// same task is unloaded so only one model per task occupies memory.
    func selectAndLoad(_ model: ModelInfo) {
        let previous = selectedModelID(for: model.task)
        makeTaskDefault(model)
        // A previous pick that is still loading is released when its load finishes (see `load`).
        if previous != model.id, isLoaded(previous) || idleUnloadedModelIDs.contains(previous) {
            setLoaded(previous, false)
            idleUnloadedModelIDs.remove(previous)
            let api = self.api
            Task { _ = try? await api.unload(modelID: previous) }
        }
        load(modelID: model.id)
    }

    /// Model selector entry point: loads an installed model, or downloads it first and loads it
    /// once the download completes (progress is visible through `pendingDownload(for:)`).
    func use(_ model: ModelInfo) {
        if isInstalled(model.id) {
            pendingLoadModelIDs[model.task] = nil
            selectAndLoad(model)
            return
        }
        guard isBackendReady else {
            lastError = Self.serviceNotRunningMessage
            return
        }
        remember([model])
        pendingLoadModelIDs[model.task] = model.id
        if isDownloading(model.id) == nil { download(model) }
    }

    /// The download job of the model a selector is waiting on for `task`, if any.
    func pendingDownload(for task: ModelTask) -> DownloadJob? {
        guard let id = pendingLoadModelIDs[task] else { return nil }
        return isDownloading(id)
    }

    /// Stops waiting to load `modelID` after its download (e.g. the download was cancelled).
    func cancelPendingLoad(modelID: String) {
        for (task, id) in pendingLoadModelIDs where id == modelID { pendingLoadModelIDs[task] = nil }
    }

    static let serviceNotRunningMessage = "The local LLM service is stopped. Start it from the status bar at the bottom of the window."

    /// True when the service released `id` on its own while idle: Generate / Transcribe may run
    /// anyway, since the service reloads it on demand (Speak and Transcribe use this).
    func canReloadAfterIdle(_ id: String) -> Bool {
        isBackendReady && isInstalled(id) && idleUnloadedModelIDs.contains(id)
    }

    /// Loads an installed model into memory. Safe to call repeatedly.
    func load(modelID: String) {
        guard isBackendReady else {
            lastError = Self.serviceNotRunningMessage
            return
        }
        guard !loadingModelIDs.contains(modelID) else { return }
        loadingModelIDs.insert(modelID)
        idleUnloadedModelIDs.remove(modelID)
        ejections[modelID] = nil
        let api = self.api
        Task {
            var released = false
            do {
                _ = try await api.load(modelID: modelID)
                if isSelectedForAnyTask(modelID) {
                    setLoaded(modelID, true)
                } else {
                    // Another model was picked while this one loaded: release it, so two models of
                    // one task don't stay resident and push the other task's model out of memory.
                    _ = try? await api.unload(modelID: modelID)
                    released = true
                }
                await refreshLoaded()
            } catch {
                report(error, context: "Couldn't load \(model(id: modelID)?.name ?? modelID)")
            }
            loadingModelIDs.remove(modelID)
            // Picked again while it was being released: load it once more.
            if released, isSelectedForAnyTask(modelID), isBackendReady { load(modelID: modelID) }
        }
    }

    /// Whether `id` is the selected model of either task (a load of anything else was superseded).
    func isSelectedForAnyTask(_ id: String) -> Bool {
        selectedTTSModelID == id || selectedSTTModelID == id
    }

    /// Unloads a model from memory (keeps it on disk).
    func eject(modelID: String) {
        setLoaded(modelID, false)
        idleUnloadedModelIDs.remove(modelID)
        useToken += 1
        ejections[modelID] = useToken
        let api = self.api
        Task {
            do { _ = try await api.unload(modelID: modelID) } catch { report(error, context: "Couldn't unload model") }
            await refreshLoaded()
        }
    }

    // MARK: - Download / delete

    func download(_ model: ModelInfo) {
        remember([model])
        download(modelID: model.id)
    }

    func download(modelID: String) {
        guard isBackendReady else {
            lastError = Self.serviceNotRunningMessage
            return
        }
        Task {
            do {
                let job = try await api.startDownload(modelID: modelID)
                upsert(job, reported: true)
                startPolling()
            } catch {
                cancelPendingLoad(modelID: modelID)
                report(error, context: "Couldn't start download")
            }
        }
    }

    func cancelDownload(_ job: DownloadJob) {
        cancelPendingLoad(modelID: job.modelId)
        Task {
            do {
                let updated = try await api.cancelDownload(jobID: job.id)
                upsert(updated, reported: true)
            } catch {
                report(error, context: "Couldn't cancel download")
            }
        }
    }

    func cancelDownload(modelID: String) {
        if let job = isDownloading(modelID) { cancelDownload(job) }
    }

    /// Deletes a downloaded model from disk. Returns freed bytes (nil on failure).
    @discardableResult
    func delete(_ model: ModelInfo) async -> Int64? {
        do {
            let result = try await api.deleteModel(modelID: model.id)
            installedModels.removeAll { $0.id == model.id }
            setLoaded(model.id, false)
            idleUnloadedModelIDs.remove(model.id)
            cancelPendingLoad(modelID: model.id)
            if var m = knownModels[model.id] { m.installed = false; knownModels[model.id] = m }
            if let i = curatedModels.firstIndex(where: { $0.id == model.id }) { curatedModels[i].installed = false }
            await refreshModels()
            await refreshStorage()
            return result.freedBytes ?? 0
        } catch {
            report(error, context: "Couldn't delete \(model.name)")
            return nil
        }
    }

    // MARK: - Errors

    func report(_ error: Error, context: String? = nil) {
        if error is CancellationError { return }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        lastError = context.map { "\($0): \(message)" } ?? message
    }

    // MARK: - Private

    private func ensureValidSelections() {
        if !installedTTSModels.isEmpty, !installedTTSModels.contains(where: { $0.id == selectedTTSModelID }) {
            selectedTTSModelID = installedTTSModels.first(where: \.isRecommended)?.id ?? installedTTSModels[0].id
        }
        if !installedSTTModels.isEmpty, !installedSTTModels.contains(where: { $0.id == selectedSTTModelID }) {
            selectedSTTModelID = installedSTTModels.first(where: \.isRecommended)?.id ?? installedSTTModels[0].id
        }
    }

    /// Merges one job into `downloads`. `reported` marks a job returned by this app's own start or
    /// cancel request: if it is already finished (a fast or cached download), its finish is handled here.
    func upsert(_ job: DownloadJob, reported: Bool = false) {
        var jobs = downloads
        if let i = jobs.firstIndex(where: { $0.id == job.id }) {
            // A late response must not turn a job polling already saw finish back into a running one;
            // the finished state stays, and its finish is still handled below for this app's own job.
            if jobs[i].isActive || !job.isActive { jobs[i] = job }
        } else {
            jobs.append(job)
        }
        applyDownloads(jobs, reported: reported ? job.id : nil)
    }

    /// Replaces `downloads`. Each job's finish is handled exactly once: when a job seen running, or
    /// reported by this app's own request, is first seen finished. Finished jobs that only show up in
    /// a listing (e.g. from before launch) are history, not news.
    func applyDownloads(_ jobs: [DownloadJob], reported: String? = nil) {
        let previouslyActive = Set(downloads.filter(\.isActive).map(\.id))
        downloads = jobs
        let finished = jobs.filter {
            !$0.isActive && !handledJobIDs.contains($0.id) && (previouslyActive.contains($0.id) || $0.id == reported)
        }
        handledJobIDs.formUnion(finished.map(\.id))
        handledJobIDs.formIntersection(jobs.map(\.id))
        if !finished.isEmpty {
            for job in finished where job.status == .failed {
                let name = model(id: job.modelId)?.name ?? job.modelId
                lastError = "Download of \(name) failed: \(job.error ?? "unknown error")"
            }
            for job in finished where job.status != .completed { cancelPendingLoad(modelID: job.modelId) }
            Task {
                await refreshModels()
                await refreshStorage()
                // Auto-select a freshly installed model if the current selection isn't usable.
                for job in finished where job.status == .completed {
                    guard let m = model(id: job.modelId) else { continue }
                    if pendingLoadModelIDs[m.task] == m.id, isInstalled(m.id) {
                        // Picked in a model selector before it was downloaded: load it now.
                        pendingLoadModelIDs[m.task] = nil
                        selectAndLoad(m)
                        continue
                    }
                    if m.task == .tts && !isInstalled(selectedTTSModelID) { selectedTTSModelID = m.id }
                    if m.task == .stt && !isInstalled(selectedSTTModelID) { selectedSTTModelID = m.id }
                }
            }
        }
        if jobs.contains(where: \.isActive) { startPolling() }
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                guard self.isBackendReady else { break }
                if let jobs = try? await self.api.downloads() {
                    let stillActive = jobs.contains(where: \.isActive)
                    if !stillActive {
                        self.pollTask = nil
                        self.applyDownloads(jobs)
                        return
                    }
                    self.applyDownloads(jobs)
                }
            }
            self?.pollTask = nil
        }
    }
}

// MARK: - Default-model helpers

extension AppState {
    /// Whether `model` is the selected default for its task.
    func isTaskDefault(_ model: ModelInfo) -> Bool {
        switch model.task {
        case .tts: return selectedTTSModelID == model.id
        case .stt: return selectedSTTModelID == model.id
        }
    }

    /// Makes `model` the default for its task (used by Speak / Transcribe).
    func makeTaskDefault(_ model: ModelInfo) {
        switch model.task {
        case .tts: selectedTTSModelID = model.id
        case .stt: selectedSTTModelID = model.id
        }
    }
}
