import Foundation

/// State for the "Browse Hugging Face" section: query, sort, filter, debounced search and results.
///
/// A single shared instance is used so the search text and results survive switching sidebar sections.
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

        var shortTitle: String {
            switch self {
            case .downloads: return "Downloads"
            case .likes: return "Likes"
            case .trending: return "Trending"
            }
        }

        var symbol: String {
            switch self {
            case .downloads: return "arrow.down.circle"
            case .likes: return "heart"
            case .trending: return "flame"
            }
        }
    }

    struct Query: Hashable {
        var task: ModelTask
        var search: String
        var sort: Sort
        var supportedOnly: Bool
        var limit: Int
    }

    static let pageSize = 50
    static let maxLimit = 200
    private static let debounceNanoseconds: UInt64 = 350_000_000
    private static let cacheLifetime: TimeInterval = 5 * 60

    // MARK: Inputs
    @Published var search = ""
    @Published var sort: Sort = .downloads
    @Published var supportedOnly = true

    // MARK: Outputs
    @Published private(set) var results: [ModelInfo] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isOffline = false
    @Published private(set) var errorMessage: String?
    /// Query whose results are currently shown.
    @Published private(set) var shownQuery: Query?

    private var limit = pageSize
    private var requestedQuery: Query?
    private var cache: [Query: (result: CatalogResult, date: Date)] = [:]
    private var inFlight: Task<Void, Never>?

    private init() {}

    var trimmedSearch: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// True when another page could be fetched for the shown query.
    var canLoadMore: Bool {
        guard let q = shownQuery, !isOffline, !isLoading else { return false }
        return results.count >= q.limit && q.limit < Self.maxLimit
    }

    /// Fetches the catalog for the current inputs. Cheap to call repeatedly: identical queries are ignored.
    /// - Parameters:
    ///   - debounce: wait briefly before fetching (used while typing).
    ///   - resetPaging: start again from the first page.
    ///   - force: bypass the local cache and the "same query" check.
    func reload(task: ModelTask, app: AppState, debounce: Bool = false, resetPaging: Bool = true, force: Bool = false) {
        guard app.isBackendReady else { return }
        if resetPaging { limit = Self.pageSize }
        let query = Query(task: task, search: trimmedSearch, sort: sort, supportedOnly: supportedOnly, limit: limit)

        if force { cache.removeAll() }
        if !force, query == requestedQuery, errorMessage == nil { return }

        inFlight?.cancel()
        requestedQuery = query

        if let cached = cache[query], Date().timeIntervalSince(cached.date) < Self.cacheLifetime {
            apply(cached.result, for: query, app: app)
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
                let result = try await api.catalog(task: query.task,
                                                   search: query.search.isEmpty ? nil : query.search,
                                                   limit: query.limit,
                                                   supportedOnly: query.supportedOnly,
                                                   sort: query.sort.rawValue)
                guard let self, !Task.isCancelled else { return }
                if !result.offline { self.cache[query] = (result, Date()) }
                self.apply(result, for: query, app: app)
            } catch {
                guard let self, !Task.isCancelled, !(error is CancellationError) else { return }
                self.isLoading = false
                self.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    func loadMore(task: ModelTask, app: AppState) {
        guard canLoadMore else { return }
        limit = min(limit + Self.pageSize, Self.maxLimit)
        reload(task: task, app: app, resetPaging: false)
    }

    func clearSearch() {
        search = ""
    }

    private func apply(_ result: CatalogResult, for query: Query, app: AppState) {
        app.remember(result.models)
        results = result.models
        isOffline = result.offline
        shownQuery = query
        isLoading = false
        errorMessage = nil
    }
}
