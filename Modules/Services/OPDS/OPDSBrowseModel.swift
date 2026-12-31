import Combine
import Foundation

/// One sorting/browsing destination advertised by an OPDS library's root feed.
struct OPDSLibrarySortOption: Identifiable, Hashable, Sendable {
    /// The destination URL, stable across root-feed refreshes.
    let id: String
    let title: String
    let url: URL
}

/// The saved-library list and the public bookstore share request, search,
/// pagination and error ownership. Layout changes never create another loader.
@MainActor
final class OPDSBrowseModel: ObservableObject {
    let route: OPDSFeedRoute
    @Published private(set) var entries: [OPDSEntry] = []
    @Published private(set) var nextPageURL: URL?
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var didLoad = false
    @Published private(set) var loadError: String?
    private(set) var failedWhileLoadingMore = false
    /// A saved OPDS/Calibre library's sort/browse destinations, from its root feed.
    @Published private(set) var sortOptions: [OPDSLibrarySortOption] = []
    @Published private(set) var selectedSortID: String?
    private var search: OPDSSearch?
    /// The list's last applied search query; empty for a catalog page.
    private(set) var query = ""
    private var requestID = UUID()
    private var libraryRootFeed: OPDSFeed?
    private var libraryRootLoaded = false
    private var selectedSortURL: URL?
    private let fetchOverride: ((URL) async throws -> OPDSFeed)?
    private let registry: SourceProviderRegistry
    /// One network task per feed address while it is in flight: `.task`, a pull-to-refresh
    /// and a source-change notification can ask for the same feed at once, and a 300-book
    /// catalog is expensive to fetch and parse twice.
    private var inFlight: [String: Task<OPDSFeed, Error>] = [:]

    /// - Parameter fetch: replaces the server request, for tests and previews.
    init(route: OPDSFeedRoute, fetch: ((URL) async throws -> OPDSFeed)? = nil, registry: SourceProviderRegistry? = nil) {
        self.route = route
        fetchOverride = fetch
        self.registry = registry ?? .shared
    }

    /// The route's source, resolved at each request (unified library 2a): Gutenberg or a saved
    /// OPDS or Calibre connection. Nil once the connection is removed.
    private var provider: (any OPDSFeedProviding)? {
        registry.opdsProvider(catalogID: route.catalogID)
    }

    private func fetch(_ url: URL, provider: any OPDSFeedProviding, isSearch: Bool) async throws -> OPDSFeed {
        let key = (isSearch ? "search:" : "feed:") + url.absoluteString
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let fetchOverride = self.fetchOverride
        let task = Task { () -> OPDSFeed in
            if let fetchOverride { return try await fetchOverride(url) }
            return try await provider.feed(url, isSearch: isSearch)
        }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return try await task.value
    }

    func load(query: String = "") async {
        let id = UUID()
        requestID = id
        isLoading = true
        loadError = nil
        failedWhileLoadingMore = false
        defer { if requestID == id { isLoading = false } }
        guard let provider, let url = URL(string: route.url) else {
            loadError = SourceFailure.connectionRemoved.localizedDescription
            return
        }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let requestURL: URL
            if !query.isEmpty {
                // Gutenberg searches its own URL; a catalog searches what its current feed or
                // its connection root advertised (sub-feeds may omit the search link).
                guard let resolved = try await searchURL(query: query, provider: provider) else {
                    loadError = localized("此目錄不支援搜尋")
                    return
                }
                requestURL = resolved
            } else { requestURL = url }
            let feed = try await fetch(requestURL, provider: provider, isSearch: !query.isEmpty)
            try Task.checkCancellation()
            guard requestID == id else { return }
            entries = feed.entries
            nextPageURL = feed.nextPageURL
            self.query = query
            if query.isEmpty { search = feed.search }
            didLoad = true
        } catch {
            guard !Task.isCancelled, requestID == id else { return }
            if !query.isEmpty, query != self.query {
                entries = []
                nextPageURL = nil
            }
            AppLogger.network("OPDS feed failed", error: SourceFailure.loggable(error), context: ["url": route.url])
            loadError = error.localizedDescription
        }
    }

    /// Resolves a search URL. A sub-feed may not carry the search link the root fed
    /// advertised, so fall back to the connection root's template once.
    private func searchURL(query: String, provider: any OPDSFeedProviding) async throws -> URL? {
        if let resolved = try await provider.searchURL(query: query, search: search) { return resolved }
        guard search == nil,
              let rootURL = provider.rootURL,
              rootURL.absoluteString != route.url else { return nil }
        let root = try await fetch(rootURL, provider: provider, isSearch: false)
        guard let rootSearch = root.search else { return nil }
        search = rootSearch
        return try await provider.searchURL(query: query, search: rootSearch)
    }

    // MARK: - Saved library root

    /// Opens a saved OPDS/Calibre library directly on its newest-arrivals feed: loads the
    /// root feed once to discover its sort destinations (e.g. By Newest, By Title, …), then
    /// loads the preferred one. A root feed that is already a book list is shown as it is.
    func loadLibrary(query: String = "", reloadRoot: Bool = false) async {
        let id = UUID()
        requestID = id
        isLoading = true
        loadError = nil
        failedWhileLoadingMore = false
        defer { if requestID == id { isLoading = false } }
        guard let provider, let rootURL = URL(string: route.url) else {
            loadError = SourceFailure.connectionRemoved.localizedDescription
            return
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !libraryRootLoaded || reloadRoot {
                let root = try await fetch(rootURL, provider: provider, isSearch: false)
                try Task.checkCancellation()
                guard requestID == id else { return }
                libraryRootFeed = root
                libraryRootLoaded = true
                let options = Self.librarySortOptions(from: root)
                sortOptions = options
                let previousSelection = selectedSortURL
                if let previousSelection, options.contains(where: { $0.url == previousSelection }) {
                    selectedSortURL = previousSelection
                    selectedSortID = previousSelection.absoluteString
                } else if let preferred = Self.defaultLibrarySort(from: root, options: options) {
                    selectedSortURL = preferred.url
                    selectedSortID = preferred.id
                } else {
                    selectedSortURL = nil
                    selectedSortID = nil
                }
            }
            guard let root = libraryRootFeed else { return }
            if !trimmed.isEmpty {
                guard let searchTemplate = root.search ?? search else {
                    loadError = localized("此目錄不支援搜尋")
                    return
                }
                guard let url = try await provider.searchURL(query: trimmed, search: searchTemplate) else {
                    loadError = localized("此目錄不支援搜尋")
                    return
                }
                let feed = try await fetch(url, provider: provider, isSearch: true)
                try Task.checkCancellation()
                guard requestID == id else { return }
                entries = feed.entries
                nextPageURL = feed.nextPageURL
                self.query = trimmed
                search = feed.search ?? searchTemplate
                didLoad = true
                return
            }
            let feed: OPDSFeed
            if let selectedSortURL {
                feed = try await fetch(selectedSortURL, provider: provider, isSearch: false)
            } else {
                feed = root
            }
            try Task.checkCancellation()
            guard requestID == id else { return }
            entries = feed.entries
            nextPageURL = feed.nextPageURL
            self.query = ""
            search = feed.search ?? root.search
            didLoad = true
        } catch {
            guard !Task.isCancelled, requestID == id else { return }
            if !trimmed.isEmpty, trimmed != self.query {
                entries = []
                nextPageURL = nil
            }
            AppLogger.network("OPDS library failed", error: SourceFailure.loggable(error), context: ["url": route.url])
            loadError = error.localizedDescription
        }
    }

    /// Switches the library to another sorting/browsing destination from its `...` menu.
    func selectSort(_ option: OPDSLibrarySortOption) async {
        selectedSortURL = option.url
        selectedSortID = option.id
        await loadLibrary(query: "")
    }

    /// The root feed's navigation entries, plus an explicit newest link when the root does
    /// not already name it as one of them.
    nonisolated static func librarySortOptions(from root: OPDSFeed) -> [OPDSLibrarySortOption] {
        var result: [OPDSLibrarySortOption] = []
        var seen = Set<String>()
        func append(title: String, url: URL) {
            let id = url.absoluteString
            guard seen.insert(id).inserted else { return }
            result.append(OPDSLibrarySortOption(id: id, title: title, url: url))
        }
        if let newest = root.newestURL,
           !root.entries.contains(where: { $0.isNavigation && $0.navigationURL == newest }) {
            append(title: localized("最近添加"), url: newest)
        }
        for entry in root.entries where entry.isNavigation {
            if let url = entry.navigationURL {
                append(title: entry.title, url: url)
            }
        }
        return result
    }

    /// The newest-arrivals destination: the root's `sort/new` link, a navigation entry whose
    /// title names newest/latest/recent, or the first destination (Talebook's root lists By
    /// Newest first). Nil when the root feed has no navigation destinations.
    nonisolated static func defaultLibrarySort(from root: OPDSFeed,
                                               options: [OPDSLibrarySortOption]) -> OPDSLibrarySortOption? {
        if let newest = root.newestURL, let match = options.first(where: { $0.url == newest }) {
            return match
        }
        if let titled = options.first(where: { isNewestTitle($0.title) }) {
            return titled
        }
        return options.first
    }

    nonisolated static func isNewestTitle(_ title: String) -> Bool {
        let folded = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !folded.isEmpty else { return false }
        let markers = [
            "newest", "recent", "latest", "by date", "sort by date",
            "最近", "最新", "新着", "新著", "신착", "신간", "최신",
        ]
        return markers.contains { folded.contains($0) }
    }

    func loadMore() async {
        guard let provider, let nextPageURL, !isLoadingMore, !isLoading else { return }
        let id = requestID
        isLoadingMore = true
        loadError = nil
        failedWhileLoadingMore = false
        defer { isLoadingMore = false }
        do {
            let feed = try await fetch(nextPageURL, provider: provider, isSearch: !query.isEmpty)
            try Task.checkCancellation()
            guard requestID == id else { return }
            let existing = Set(entries.map(\.id))
            entries.append(contentsOf: feed.entries.filter { !existing.contains($0.id) })
            self.nextPageURL = feed.nextPageURL
        } catch {
            guard !Task.isCancelled, requestID == id else { return }
            failedWhileLoadingMore = true
            AppLogger.network("OPDS next page failed", error: SourceFailure.loggable(error), context: ["url": nextPageURL.absoluteString])
            loadError = error.localizedDescription
        }
    }
}
