import Combine
import Foundation
import SwiftUI

/// Sidebar destinations.
enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case speak, transcribe, models, history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .speak: return "Speak"
        case .transcribe: return "Transcribe"
        case .models: return "Models"
        case .history: return "History"
        }
    }

    var symbol: String {
        switch self {
        case .speak: return "waveform"
        case .transcribe: return "text.bubble"
        case .models: return "square.stack.3d.up"
        case .history: return "clock.arrow.circlepath"
        }
    }

    /// ⌘1…⌘4
    var shortcut: KeyEquivalent {
        switch self {
        case .speak: return "1"
        case .transcribe: return "2"
        case .models: return "3"
        case .history: return "4"
        }
    }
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
    /// Navigation: other screens may set this (e.g. jump to `.models`).
    @Published var selectedSection: SidebarSection = .speak
    /// User-facing error message; RootView shows it as an alert. Set to nil to dismiss.
    @Published var lastError: String?

    @Published var selectedTTSModelID: String {
        didSet { AppSettings.selectedTTSModel = selectedTTSModelID }
    }
    @Published var selectedSTTModelID: String {
        didSet { AppSettings.selectedSTTModel = selectedSTTModelID }
    }

    /// Models seen anywhere (catalog searches etc.), so `model(id:)` can resolve downloads started from the catalog.
    private var knownModels: [String: ModelInfo] = [:]
    private var pollTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(backend: BackendManager) {
        AppSettings.registerDefaults()
        self.backend = backend
        self.backendStatus = backend.status
        self.selectedTTSModelID = AppSettings.selectedTTSModel
        self.selectedSTTModelID = AppSettings.selectedSTTModel

        backend.$status
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self else { return }
                let becameReady = status == .ready && self.backendStatus != .ready
                self.backendStatus = status
                if becameReady { Task { await self.refreshAll() } }
            }
            .store(in: &cancellables)
    }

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
        _ = await (installed, curated, jobs)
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

    // MARK: - Download / delete

    func download(_ model: ModelInfo) {
        remember([model])
        download(modelID: model.id)
    }

    func download(modelID: String) {
        guard isBackendReady else {
            lastError = "The engine isn't running yet. Start it and try again."
            return
        }
        Task {
            do {
                let job = try await api.startDownload(modelID: modelID)
                upsert(job)
                startPolling()
            } catch {
                report(error, context: "Couldn't start download")
            }
        }
    }

    func cancelDownload(_ job: DownloadJob) {
        Task {
            do {
                let updated = try await api.cancelDownload(jobID: job.id)
                upsert(updated)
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

    private func upsert(_ job: DownloadJob) {
        var jobs = downloads
        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = job } else { jobs.append(job) }
        applyDownloads(jobs)
    }

    private func applyDownloads(_ jobs: [DownloadJob]) {
        let previouslyActive = Set(downloads.filter(\.isActive).map(\.id))
        downloads = jobs
        let finished = jobs.filter { previouslyActive.contains($0.id) && !$0.isActive }
        if !finished.isEmpty {
            for job in finished where job.status == .failed {
                let name = model(id: job.modelId)?.name ?? job.modelId
                lastError = "Download of \(name) failed: \(job.error ?? "unknown error")"
            }
            Task {
                await refreshModels()
                await refreshStorage()
                // Auto-select a freshly installed model if the current selection isn't usable.
                for job in finished where job.status == .completed {
                    guard let m = model(id: job.modelId) else { continue }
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
