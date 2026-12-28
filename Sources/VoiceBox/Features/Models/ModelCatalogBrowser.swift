import Foundation

/// State for the model browser sheet: query, sort, debounced server-side search and an
/// infinitely scrolling result list fetched page by page with the service's catalog cursor.
///
/// A single shared instance keeps the search text and loaded pages across closing and reopening
/// the sheet.
@MainActor
final class ModelCatalogBrowser: ObservableObject {
    static let shared = ModelCatalogBrowser()

    enum Sort: String, CaseIterable, Identifiable {
        case downloads, likes, trending

        var id: String { rawValue }

        var title: String {
            switch self {
            case .downloads: return "Most Downloaded"
            case .likes: return "Most Liked"
            case .trending: return "Trending"
            }
        }
    }

    struct Query: Hashable {
        var task: ModelTask
        var search: String
        var sort: Sort
        var supportedOnly: Bool
    }

    static let pageSize = 40
    /// Start fetching the next page when a row this close to the end appears.
    static let prefetchDistance = 8
    private static let debounceNanoseconds: UInt64 = 350_000_000
    private static let cacheLifetime: TimeInterval = 5 * 60

    // MARK: Inputs
    @Published var search = ""
    @Published var sort: Sort = .downloads
    @Published var supportedOnly = true

    // MARK: Outputs
    @Published private(set) var results: [ModelInfo] = []
    /// First page in flight (rows of the previous query stay visible meanwhile).
    @Published private(set) var isLoading = false
    /// A further page is in flight.
    @Published private(set) var isLoadingMore = false
    @Published private(set) var isOffline = false
    @Published private(set) var notice: String?
    /// First-page failure.
    @Published private(set) var errorMessage: String?
    /// Next-page failure; the list stays and offers a retry row.
    @Published private(set) var loadMoreError: String?
    /// Query whose results are currently shown.
    @Published private(set) var shownQuery: Query?
    /// Cursor of the next page; nil when everything was loaded.
    @Published private(set) var nextCursor: String?

    private var requestedQuery: Query?
    private var serviceInstanceID: String?
    /// Loaded pages per query, so switching tasks back and forth doesn't refetch.
    private var cache = BoundedCache<Query, Snapshot>(capacity: 16)
    private var inFlight: Task<Void, Never>?

    private struct Snapshot {
        var results: [ModelInfo]
        var nextCursor: String?
        var offline: Bool
        var date: Date
        var notice: String?
    }

    init() {}

    deinit { inFlight?.cancel() }

    var trimmedSearch: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Keep URL query strings, fragments and file paths out of the Hub search.
    static func searchTerm(_ input: String) -> String? {
        let hosts = ["huggingface.co", "www.huggingface.co", "hf.co"]
        let bareLink = hosts.contains { input.lowercased().hasPrefix($0 + "/") }
        if !bareLink && !input.contains("://") {
            // A bare ID or prefix has one slash and a Hub owner, never a host or directory tree.
            guard !input.contains("\\") else { return nil }
            if input.contains("/") {
                guard input.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]*/[A-Za-z0-9_.-]*$"#,
                                  options: .regularExpression) != nil else { return nil }
            }
            return input
        }
        guard let url = URLComponents(string: bareLink ? "https://" + input : input),
              let host = url.host?.lowercased(), hosts.contains(host),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count >= 2, !["datasets", "spaces", "collections"].contains(parts[0]) else { return nil }
        return parts.prefix(2).joined(separator: "/")
    }

    /// True when another page exists for the shown query.
    var hasMore: Bool { nextCursor != nil && !isOffline }

    /// Fetches the first page for the current inputs. Cheap to call repeatedly: an identical query is ignored.
    /// - Parameters:
    ///   - debounce: wait briefly before fetching (used while typing).
    ///   - force: bypass the local cache and the "same query" check.
    func reload(task: ModelTask, app: AppState, debounce: Bool = false, force: Bool = false) {
        guard app.isBackendReady else { return }
        // Reinstalling the service can change which model families it can run.
        if serviceInstanceID != app.backend.health?.instanceId {
            serviceInstanceID = app.backend.health?.instanceId
            cache.removeAll()
            requestedQuery = nil
            results = []
            nextCursor = nil
        }
        guard let term = Self.searchTerm(trimmedSearch) else {
            inFlight?.cancel()
            requestedQuery = nil
            isLoadingMore = false
            loadMoreError = nil
            let query = Query(task: task, search: "", sort: sort, supportedOnly: supportedOnly)
            show(Snapshot(results: [], nextCursor: nil, offline: false, date: Date(),
                          notice: "Enter a model name, owner/model ID or Hugging Face model link."), for: query)
            return
        }
        let query = Query(task: task, search: term, sort: sort, supportedOnly: supportedOnly)

        if force { cache.removeAll() }
        if !force, query == requestedQuery, errorMessage == nil { return }

        // A new query: drop any stale request, including a pending next page.
        inFlight?.cancel()
        requestedQuery = query
        isLoadingMore = false
        loadMoreError = nil

        if let cached = cache[query], Date().timeIntervalSince(cached.date) < Self.cacheLifetime {
            show(cached, for: query)
            return
        }

        isLoading = true
        errorMessage = nil
        let api = app.api
        inFlight = Task { [weak self] in
            if debounce {
                try? await Task.sleep(nanoseconds: Self.debounceNanoseconds)
                if Task.isCancelled { return }
            }
            do {
                let page = try await Self.fetch(api: api, query: query, cursor: nil)
                guard let self, !Task.isCancelled, self.requestedQuery == query else { return }
                app.remember(page.models)
                let snapshot = Snapshot(results: Self.unique(page.models), nextCursor: page.nextCursor,
                                        offline: page.offline, date: Date(), notice: page.notice)
                if !page.offline { self.cache[query] = snapshot }
                self.show(snapshot, for: query)
            } catch {
                guard let self, !Task.isCancelled, !(error is CancellationError), self.requestedQuery == query else { return }
                self.isLoading = false
                self.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Call from each row's `onAppear`: prefetches the next page a few rows before the end.
    func rowAppeared(_ model: ModelInfo, app: AppState) {
        guard hasMore, loadMoreError == nil else { return }
        let tail = results.suffix(Self.prefetchDistance)
        if tail.contains(where: { $0.id == model.id }) { loadMore(app: app) }
    }

    /// Fetches the next page of the shown query.
    func loadMore(app: AppState) {
        guard app.isBackendReady, let query = shownQuery, query == requestedQuery,
              let cursor = nextCursor, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        loadMoreError = nil
        let api = app.api
        inFlight = Task { [weak self] in
            do {
                let page = try await Self.fetch(api: api, query: query, cursor: cursor)
                guard let self, !Task.isCancelled, self.shownQuery == query, self.nextCursor == cursor else { return }
                self.isLoadingMore = false
                if page.offline {
                    self.loadMoreError = "Can't reach Hugging Face right now."
                    return
                }
                app.remember(page.models)
                let known = Set(self.results.map(\.id))
                self.results += Self.unique(page.models).filter { !known.contains($0.id) }
                self.nextCursor = page.nextCursor
                self.cache[query] = Snapshot(results: self.results, nextCursor: self.nextCursor, offline: false, date: Date())
            } catch {
                guard let self, !Task.isCancelled, !(error is CancellationError), self.shownQuery == query else { return }
                self.isLoadingMore = false
                self.loadMoreError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    func clearSearch() {
        search = ""
    }

    private static func fetch(api: APIClient, query: Query, cursor: String?) async throws -> CatalogResult {
        try await api.catalog(task: query.task,
                              search: query.search.isEmpty ? nil : query.search,
                              limit: pageSize,
                              supportedOnly: query.supportedOnly,
                              sort: query.sort.rawValue,
                              cursor: cursor)
    }

    private static func unique(_ models: [ModelInfo]) -> [ModelInfo] {
        var seen = Set<String>()
        return models.filter { seen.insert($0.id).inserted }
    }

    private func show(_ snapshot: Snapshot, for query: Query) {
        notice = snapshot.notice
        results = snapshot.results
        nextCursor = snapshot.nextCursor
        isOffline = snapshot.offline
        shownQuery = query
        isLoading = false
        errorMessage = nil
    }
}
