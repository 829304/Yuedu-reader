import Foundation
import Testing
@testable import yuedu_app

/// Unified library 2a: what `OPDSBrowseModel` shows and requests, written against the model
/// before it browsed through a provider. Moving the fetch into `OPDSProvider` and
/// `GutenbergProvider` must leave every one of these unchanged.
@MainActor
@Suite("OPDS browse model behavior", .serialized)
struct OPDSBrowseModelBehaviorTests {
    @Test("a removed connection shows the existing message")
    func removedConnection() async {
        let model = OPDSBrowseModel(route: OPDSFeedRoute(catalogID: "removed-\(UUID().uuidString)", url: "https://opds.example/", title: "Gone"))
        await model.load()
        #expect(model.loadError == localized("書庫連線已移除，請重新加入伺服器。"))
        #expect(!model.didLoad)
    }

    @Test("a failure shows the failure's own text", arguments: [
        OPDSError.authenticationFailed as Error, OPDSError.http(500), OPDSError.loginPage, URLError(.notConnectedToInternet), URLError(.timedOut),
    ])
    func failureText(_ failure: Error) async {
        let model = OPDSBrowseModel(route: gutenbergRoute) { _ in throw failure }
        await model.load()
        #expect(model.loadError == failure.localizedDescription)
        #expect(!model.didLoad)
    }

    @Test("a Gutenberg search goes to Gutenberg's search URL")
    func gutenbergSearch() async {
        var requested: [URL] = []
        let model = OPDSBrowseModel(route: gutenbergRoute) { url in
            requested.append(url)
            return OPDSFeed()
        }
        await model.load(query: "  dune ")
        #expect(requested == [PublicLibrary.gutenbergSearchURL(query: "dune")])
        #expect(model.didLoad)
    }

    @Test("a catalog whose root has no search says so; one with a template searches through it")
    func catalogSearch() async throws {
        let store = RemoteLibraryConnectionStore.shared
        let connection = store.add(name: "Behavior fixture", url: "https://opds.example/root", username: nil, password: nil, kind: .opds)
        defer { store.remove(connection) }
        let route = OPDSFeedRoute(catalogID: connection.id, url: "https://opds.example/root", title: "Root")

        let plain = OPDSBrowseModel(route: route) { _ in OPDSFeed() }
        await plain.load()
        await plain.load(query: "abc")
        #expect(plain.loadError == localized("此目錄不支援搜尋"))

        var requested: [URL] = []
        let templated = OPDSBrowseModel(route: route) { url in
            requested.append(url)
            var feed = OPDSFeed()
            feed.search = .template("https://opds.example/search?q={searchTerms}", baseURL: URL(string: "https://opds.example/root")!)
            return feed
        }
        await templated.load()
        await templated.load(query: "三體")
        #expect(requested.first == URL(string: "https://opds.example/root"))
        #expect(requested.last == OPDSClient.resolveSearchTemplate("https://opds.example/search?q={searchTerms}",
                                                                    baseURL: URL(string: "https://opds.example/root")!, query: "三體"))
        #expect(templated.loadError == nil)
    }

    @Test("a failed next page keeps the entries and shows the error")
    func failedNextPage() async {
        let next = URL(string: "https://www.gutenberg.org/ebooks/search.opds/?start_index=26")!
        var entry = OPDSEntry(id: "urn:1", title: "A")
        entry.navigationURL = URL(string: "https://www.gutenberg.org/ebooks/1")
        let model = OPDSBrowseModel(route: gutenbergRoute) { url in
            if url == next { throw URLError(.networkConnectionLost) }
            var feed = OPDSFeed()
            feed.entries = [entry]
            feed.nextPageURL = next
            return feed
        }
        await model.load()
        await model.loadMore()
        #expect(model.entries.map(\.id) == ["urn:1"])
        #expect(model.failedWhileLoadingMore)
        #expect(model.loadError == URLError(.networkConnectionLost).localizedDescription)
    }

    @Test("a saved library opens on its newest sort feed and keeps the sort destinations")
    func libraryOpensOnNewest() async throws {
        let store = RemoteLibraryConnectionStore.shared
        let connection = store.add(name: "Library fixture", url: "https://opds.example/root", username: nil, password: nil, kind: .opds)
        defer { store.remove(connection) }
        let rootURL = URL(string: "https://opds.example/root")!
        let newestURL = URL(string: "https://opds.example/root/newest")!
        let titleURL = URL(string: "https://opds.example/root/title")!
        let route = OPDSFeedRoute(catalogID: connection.id, url: rootURL.absoluteString, title: "Library", presentation: .library)
        var requested: [URL] = []
        let model = OPDSBrowseModel(route: route) { url in
            requested.append(url)
            if url == rootURL {
                var feed = OPDSFeed()
                feed.entries = [
                    OPDSEntry(id: titleURL.absoluteString, title: "By Title", navigationURL: titleURL),
                    OPDSEntry(id: newestURL.absoluteString, title: "By Newest", navigationURL: newestURL),
                ]
                return feed
            }
            if url == newestURL {
                var feed = OPDSFeed()
                feed.entries = [OPDSEntry(id: "newest-book", title: "Newest Book")]
                return feed
            }
            var feed = OPDSFeed()
            feed.entries = [OPDSEntry(id: "title-book", title: "Title Book")]
            return feed
        }
        await model.loadLibrary()
        #expect(requested == [rootURL, newestURL])
        #expect(model.sortOptions.map(\.title) == ["By Title", "By Newest"])
        #expect(model.selectedSortID == newestURL.absoluteString)
        #expect(model.entries.map(\.title) == ["Newest Book"])

        let titleOption = try #require(model.sortOptions.first { $0.title == "By Title" })
        await model.selectSort(titleOption)
        #expect(requested == [rootURL, newestURL, titleURL])
        #expect(model.selectedSortID == titleURL.absoluteString)
        #expect(model.entries.map(\.title) == ["Title Book"])
    }

    @Test("a library root that already lists books is shown without a second request")
    func libraryRootOfBooks() async {
        let store = RemoteLibraryConnectionStore.shared
        let connection = store.add(name: "Book root fixture", url: "https://opds.example/root", username: nil, password: nil, kind: .opds)
        defer { store.remove(connection) }
        let route = OPDSFeedRoute(catalogID: connection.id, url: "https://opds.example/root", title: "Root", presentation: .library)
        let requests = Locked(0)
        let model = OPDSBrowseModel(route: route) { _ in
            requests.withLock { $0 += 1 }
            var feed = OPDSFeed()
            feed.entries = [OPDSEntry(id: "root-book", title: "Root Book")]
            return feed
        }
        await model.loadLibrary()
        #expect(requests.withLock { $0 } == 1)
        #expect(model.sortOptions.isEmpty)
        #expect(model.selectedSortID == nil)
        #expect(model.entries.map(\.title) == ["Root Book"])
    }

    @Test("the root's newest link wins, then a newest title, then the first destination")
    func libraryDefaultSortPreference() {
        let rootURL = URL(string: "https://opds.example/root")!
        let newestURL = URL(string: "https://opds.example/root/newest")!
        let titleURL = URL(string: "https://opds.example/root/title")!
        let titleEntry = OPDSEntry(id: titleURL.absoluteString, title: "By Title", navigationURL: titleURL)
        let newestEntry = OPDSEntry(id: newestURL.absoluteString, title: "Recently Added", navigationURL: newestURL)

        var noLinks = OPDSFeed()
        noLinks.entries = [titleEntry, newestEntry]
        let withTitle = OPDSBrowseModel.librarySortOptions(from: noLinks)
        #expect(OPDSBrowseModel.defaultLibrarySort(from: noLinks, options: withTitle)?.title == "Recently Added")

        var withLink = noLinks
        withLink.newestURL = newestURL
        let withLinkOptions = OPDSBrowseModel.librarySortOptions(from: withLink)
        #expect(withLinkOptions.count == 2, "the newest URL already named by an entry is not duplicated")
        #expect(OPDSBrowseModel.defaultLibrarySort(from: withLink, options: withLinkOptions)?.url == newestURL)

        var firstOnly = OPDSFeed()
        firstOnly.entries = [titleEntry]
        let firstOptions = OPDSBrowseModel.librarySortOptions(from: firstOnly)
        #expect(OPDSBrowseModel.defaultLibrarySort(from: firstOnly, options: firstOptions)?.title == "By Title")

        #expect(OPDSBrowseModel.isNewestTitle("By Newest"))
        #expect(OPDSBrowseModel.isNewestTitle("最新上架"))
        #expect(!OPDSBrowseModel.isNewestTitle("By Title"))
    }

    @Test("search inside a library uses its root search and clearing returns to the selected sort")
    func librarySearchReturnsToSelectedSort() async throws {
        let store = RemoteLibraryConnectionStore.shared
        let connection = store.add(name: "Search fixture", url: "https://opds.example/root", username: nil, password: nil, kind: .opds)
        defer { store.remove(connection) }
        let rootURL = URL(string: "https://opds.example/root")!
        let newestURL = URL(string: "https://opds.example/root/newest")!
        let searchURL = URL(string: "https://opds.example/search?q=dune")!
        let route = OPDSFeedRoute(catalogID: connection.id, url: rootURL.absoluteString, title: "Library", presentation: .library)
        var requested: [URL] = []
        let model = OPDSBrowseModel(route: route) { url in
            requested.append(url)
            var feed = OPDSFeed()
            if url == rootURL {
                feed.search = .template("https://opds.example/search?q={searchTerms}", baseURL: rootURL)
                feed.entries = [OPDSEntry(id: newestURL.absoluteString, title: "By Newest", navigationURL: newestURL)]
            } else if url == searchURL {
                feed.entries = [OPDSEntry(id: "search-book", title: "Dune")]
            } else {
                feed.entries = [OPDSEntry(id: "newest-book", title: "Newest Book")]
            }
            return feed
        }
        await model.loadLibrary()
        await model.loadLibrary(query: "dune")
        #expect(model.entries.map(\.title) == ["Dune"])
        await model.loadLibrary(query: "")
        #expect(requested == [rootURL, newestURL, searchURL, newestURL])
        #expect(model.entries.map(\.title) == ["Newest Book"])
    }

    @Test("a subdirectory search falls back to the connection root's search template")
    func subdirectorySearchUsesRootSearch() async throws {
        let store = RemoteLibraryConnectionStore.shared
        let connection = store.add(
            name: "Subdirectory fixture", url: "https://sub.opds.example/opds",
            username: nil, password: nil, kind: .opds
        )
        defer { store.remove(connection) }
        let rootURL = URL(string: "https://sub.opds.example/opds")!
        let subURL = URL(string: "https://sub.opds.example/opds/newest")!
        let searchURL = URL(string: "https://sub.opds.example/search?q=dune")!
        var requested: [URL] = []
        let model = OPDSBrowseModel(route: OPDSFeedRoute(
            catalogID: connection.id, url: subURL.absoluteString, title: "Newest"
        )) { url in
            requested.append(url)
            var feed = OPDSFeed()
            if url == rootURL {
                feed.search = .template("https://sub.opds.example/search?q={searchTerms}", baseURL: rootURL)
            } else if url == subURL {
                feed.entries = [OPDSEntry(id: "newest", title: "Newest Book")]
            } else if url == searchURL {
                feed.entries = [OPDSEntry(id: "found", title: "Dune")]
            }
            return feed
        }
        await model.load()
        await model.load(query: "dune")
        await model.load(query: "dune")
        #expect(requested == [subURL, rootURL, searchURL, searchURL])
        #expect(model.entries.map(\.title) == ["Dune"])
    }

    @Test("a failed new search clears old results; a failed retry keeps the same query's results")
    func failedSearchResults() async throws {
        let store = RemoteLibraryConnectionStore.shared
        let connection = store.add(
            name: "Search state fixture", url: "https://state.opds.example/opds",
            username: nil, password: nil, kind: .opds
        )
        defer { store.remove(connection) }
        let rootURL = URL(string: "https://state.opds.example/opds")!
        let newestURL = URL(string: "https://state.opds.example/newest")!
        let duneURL = URL(string: "https://state.opds.example/search?q=dune")!
        let otherURL = URL(string: "https://state.opds.example/search?q=other")!
        var failOther = false
        let route = OPDSFeedRoute(
            catalogID: connection.id, url: rootURL.absoluteString, title: "Library", presentation: .library
        )
        let model = OPDSBrowseModel(route: route) { url in
            if url == otherURL, failOther { throw URLError(.notConnectedToInternet) }
            var feed = OPDSFeed()
            if url == rootURL {
                feed.search = .template("https://state.opds.example/search?q={searchTerms}", baseURL: rootURL)
                feed.entries = [OPDSEntry(id: newestURL.absoluteString, title: "By Newest", navigationURL: newestURL)]
            } else if url == newestURL {
                feed.entries = [OPDSEntry(id: "newest", title: "Newest Book")]
            } else if url == duneURL {
                feed.entries = [OPDSEntry(id: "dune", title: "Dune")]
            } else if url == otherURL {
                feed.entries = [OPDSEntry(id: "other", title: "Other")]
            }
            return feed
        }
        await model.loadLibrary()
        await model.loadLibrary(query: "dune")
        #expect(model.entries.map(\.title) == ["Dune"])

        failOther = true
        await model.loadLibrary(query: "other")
        #expect(model.entries.isEmpty)
        #expect(model.loadError != nil)

        failOther = false
        await model.loadLibrary(query: "other")
        #expect(model.entries.map(\.title) == ["Other"])
        failOther = true
        await model.loadLibrary(query: "other")
        #expect(model.entries.map(\.title) == ["Other"])
        #expect(model.loadError != nil)
    }

    private var gutenbergRoute: OPDSFeedRoute {
        OPDSFeedRoute(catalogID: PublicLibraryID.gutenberg.rawValue, url: "https://www.gutenberg.org/ebooks/search.opds/", title: "Gutenberg")
    }
}
