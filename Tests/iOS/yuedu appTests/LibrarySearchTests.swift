import Foundation
import SwiftUI
import Testing
@testable import yuedu_app

/// Unified search 4b-2: 搜索 asks every saved OPDS and Calibre library on submit, each on its
/// own, and one library failing marks only its own answer.
@MainActor
@Suite("Library search", .serialized)
struct LibrarySearchTests {
    @Test("each library answers on its own: results, empty, Calibre's and Talebook's 404, offline, no search")
    func eachLibraryAnswers() async throws {
        let found = library("found", kind: .opds) { request in
            request.url?.path == "/search" ? .feed(Self.bookFeed) : .feed(Self.rootWithSearch)
        }
        let empty = library("empty", kind: .opds) { request in
            request.url?.path == "/search" ? .feed(Self.emptyFeed) : .feed(Self.rootWithSearch)
        }
        let calibre = library("calibre", kind: .calibre) { request in
            request.url?.path == "/search" ? .status(404, "No books found") : .feed(Self.rootWithSearch)
        }
        let talebook = library("talebook", kind: .opds) { request in
            request.url?.path == "/search"
                ? .status(404, "<html><title>404: No results found</title><body>404: No results found</body></html>")
                : .feed(Self.rootWithSearch)
        }
        let missing = library("missing", kind: .opds) { _ in .status(404, "Not found") }
        let offline = library("offline", kind: .opds) { _ in .fail(URLError(.notConnectedToInternet)) }
        let noSearch = library("nosearch", kind: .opds) { _ in .feed(Self.emptyFeed) }
        let search = LibrarySearch(providers: { [found, empty, calibre, talebook, missing, offline, noSearch] })

        var answers: [String: LibrarySearchAnswer] = [:]
        await search.search("三體") { answers[$0.connectionID] = $0 }

        #expect(answers[found.instance.id]?.outcome == .results)
        #expect(answers[found.instance.id]?.entries.count == 1)
        #expect(answers[empty.instance.id]?.outcome == .empty)
        #expect(answers[calibre.instance.id]?.outcome == .empty, "Calibre answers an empty search with 404")
        #expect(answers[talebook.instance.id]?.outcome == .empty, "Talebook answers an empty search with 404")
        guard case .failed = answers[missing.instance.id]?.outcome else {
            Issue.record("a generic 404 must remain a failure, got \(String(describing: answers[missing.instance.id]))")
            return
        }
        guard case .failed(let reason) = answers[offline.instance.id]?.outcome else {
            Issue.record("offline should fail, got \(String(describing: answers[offline.instance.id]))")
            return
        }
        #expect(!reason.isEmpty)
        #expect(answers[noSearch.instance.id]?.outcome == .noSearch, "no search link is not a failure")
    }

    @Test("Talebook's /opds path search template resolves and its 404 no-results is empty")
    func talebookPathSearch() async throws {
        let root = URL(string: "https://talebook-path.library.test/opds")!
        LibraryStub.setHandler(for: root) { request in
            let path = request.url?.path ?? ""
            if path == "/opds" { return .feed(Self.talebookRoot) }
            if path == "/opds/search/三體" { return .feed(Self.bookFeed) }
            if path == "/opds/search/無此書" {
                return .status(404, "<html><title>404: No results found</title><body>404: No results found</body></html>")
            }
            return .status(404, "Not found")
        }
        let connection = OPDSCatalog(name: "Talebook", url: root.absoluteString, kind: .opds)
        let provider = OPDSProvider(connection: connection) {
            OPDSClient(kind: .opds, httpClient: LibraryStub.client(base: root))
        }
        let search = LibrarySearch(providers: { [provider] })

        var found: LibrarySearchAnswer?
        await search.search("三體") { found = $0 }
        #expect(found?.outcome == .results)
        #expect(found?.entries.count == 1)

        var missing: LibrarySearchAnswer?
        await search.search("無此書") { missing = $0 }
        #expect(missing?.outcome == .empty)
    }

    /// Search 9b: Gutenberg is searched with the libraries when the search is sent, its terms'
    /// "on submit" (PublicLibraries.md), instead of a row that opened its own page.
    @Test("Gutenberg answers with the libraries, asking only its search page")
    func gutenbergJoins() async {
        var requested: [URL] = []
        let availability = PublicLibraryAvailability(defaults: UserDefaults(suiteName: "library-search-\(UUID().uuidString)")!)
        let gutenberg = GutenbergProvider(availability: availability) { url in
            requested.append(url)
            var entry = OPDSEntry(id: "https://www.gutenberg.org/ebooks/1342.opds", title: "Pride and Prejudice")
            entry.navigationURL = URL(string: "https://www.gutenberg.org/ebooks/1342.opds")
            var feed = OPDSFeed()
            feed.entries = [entry]
            return feed
        }
        var answers: [String: LibrarySearchAnswer] = [:]
        await LibrarySearch(providers: { [gutenberg] }).search("austen") { answers[$0.connectionID] = $0 }

        #expect(requested == [PublicLibrary.gutenbergSearchURL(query: "austen")], "no root first, no second page")
        #expect(answers[gutenberg.instance.id]?.outcome == .results)
        #expect(answers[gutenberg.instance.id]?.entries.count == 1)
    }

    @Test("the libraries asked: saved OPDS and Calibre, then Gutenberg where it is offered; never WebDAV")
    func defaultLibraries() {
        let availability = PublicLibraryAvailability(defaults: UserDefaults(suiteName: "library-search-\(UUID().uuidString)")!)
        let gutenberg = GutenbergProvider(availability: availability) { _ in OPDSFeed() }
        let opds = OPDSCatalog(name: "家裡", url: "https://home.library.test/opds", kind: .opds)
        let webDAV = OPDSCatalog(name: "雲端", url: "https://dav.library.test/", kind: .webDAV)
        func ids() -> [String] {
            LibrarySearch.libraries(catalogs: [opds, webDAV], gutenberg: gutenberg) { catalog in
                OPDSProvider(connection: catalog, store: .shared)
            }.map(\.instance.id)
        }
        #expect(ids() == [opds.id, PublicLibraryID.gutenberg.rawValue])
        availability.receive(countryCode: "CHN")
        #expect(ids() == [opds.id], "no public libraries in the China region")
    }

    @Test("the model shows the books it found and the libraries that failed, with their names")
    func modelSections() async throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let found = library("found", name: "家裡的 Calibre", kind: .opds) { request in
            request.url?.path == "/search" ? .feed(Self.bookFeed) : .feed(Self.rootWithSearch)
        }
        let offline = library("offline", name: "公司書庫", kind: .opds) { _ in .fail(URLError(.notConnectedToInternet)) }
        let model = LibrarySearchModel(search: LibrarySearch(providers: { [found, offline] }))

        model.start("三體", store: store)
        #expect(model.isSearching)
        await model.waitForTesting()

        #expect(!model.isSearching)
        let match = try #require(model.matches.first)
        let display = MetadataDisplay.current
        #expect(model.matches.count == 1)
        #expect(match.rowContent.title == display.text("三體"))
        #expect(match.rowContent.author == display.text("劉慈欣"))
        #expect(match.rowContent.detail == "家裡的 Calibre")
        if case .opdsEntry = match.route.opening {} else {
            Issue.record("a library book opens its OPDS entry, got \(match.route.opening)")
        }
        #expect(model.failures.map(\.name) == ["公司書庫"])

        model.clear()
        #expect(model.matches.isEmpty && model.failures.isEmpty && !model.isSearching)
    }

    @Test("a library that takes too long fails on its own; the others still answer")
    func timeout() async throws {
        let found = library("quick", kind: .opds) { request in
            request.url?.path == "/search" ? .feed(Self.bookFeed) : .feed(Self.rootWithSearch)
        }
        let slow = library("slow", kind: .opds) { _ in .never }
        let search = LibrarySearch(providers: { [found, slow] }, timeout: .milliseconds(300))

        var answers: [String: LibrarySearchAnswer] = [:]
        await search.search("三體") { answers[$0.connectionID] = $0 }

        #expect(answers[found.instance.id]?.outcome == .results)
        guard case .failed = answers[slow.instance.id]?.outcome else {
            Issue.record("the slow library should time out, got \(String(describing: answers[slow.instance.id]))")
            return
        }
    }

    @Test("the root is read once: a second search sends only the search")
    func rootOnce() async throws {
        var paths: [String] = []
        let found = library("once", kind: .opds) { request in
            paths.append(request.url?.path ?? "")
            return request.url?.path == "/search" ? .feed(Self.bookFeed) : .feed(Self.rootWithSearch)
        }
        let search = LibrarySearch(providers: { [found] })
        await search.search("三體") { _ in }
        await search.search("球狀閃電") { _ in }
        #expect(paths == ["/root", "/search", "/search"])
    }

    @Test("a saved library's search follows next pages, keeping earlier results if a next page fails")
    func multiPageSearch() async {
        let multi = library("multi-page", kind: .opds) { request in
            if request.url?.path == "/search" {
                return request.url?.query?.contains("page=2") == true
                    ? .feed(Self.secondPageFeed)
                    : .feed(Self.firstPageFeed)
            }
            return .feed(Self.rootWithSearch)
        }
        var answer: LibrarySearchAnswer?
        await LibrarySearch(providers: { [multi] }).search("三體") { answer = $0 }
        let titles = answer?.entries.compactMap { entry -> String? in
            guard case .item(let record, _, _) = entry else { return nil }
            return record.title
        }
        #expect(titles == ["三體", "球狀閃電"])

        let brokenNext = library("broken-next", kind: .opds) { request in
            if request.url?.path == "/search" {
                return request.url?.query?.contains("page=2") == true
                    ? .status(404, "Not found")
                    : .feed(Self.firstPageFeed)
            }
            return .feed(Self.rootWithSearch)
        }
        var partial: LibrarySearchAnswer?
        await LibrarySearch(providers: { [brokenNext] }).search("三體") { partial = $0 }
        #expect(partial?.outcome == .results)
        #expect(partial?.entries.count == 1)
    }

    @Test("editing a connection URL invalidates its cached search template")
    func editedConnectionRefreshesSearchTemplate() async {
        let rootA = URL(string: "https://edit-a.library.test/root")!
        let rootB = URL(string: "https://edit-b.library.test/root")!
        let id = UUID().uuidString
        var pathsA: [String] = []
        var pathsB: [String] = []
        LibraryStub.setHandler(for: rootA) { request in
            pathsA.append(request.url?.path ?? "")
            return request.url?.path == "/search" ? .feed(Self.bookFeed) : .feed(Self.rootWithSearch)
        }
        LibraryStub.setHandler(for: rootB) { request in
            pathsB.append(request.url?.path ?? "")
            return request.url?.path == "/search" ? .feed(Self.bookFeed) : .feed(Self.rootWithSearch)
        }
        func provider(_ root: URL) -> OPDSProvider {
            let connection = OPDSCatalog(id: id, name: "Edited", url: root.absoluteString, kind: .opds)
            return OPDSProvider(connection: connection) {
                OPDSClient(kind: .opds, httpClient: LibraryStub.client(base: root))
            }
        }
        let providerA = provider(rootA)
        let providerB = provider(rootB)
        var current = providerA
        let search = LibrarySearch(providers: { [current] })
        await search.search("三體") { _ in }
        current = providerB
        await search.search("三體") { _ in }
        #expect(pathsA == ["/root", "/search"])
        #expect(pathsB == ["/root", "/search"])
    }

    @Test("the iOS 17 row asks for the cover with its library's headers, and the table reloads for it")
    func iOS17Row() async throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let found = library("row", kind: .opds) { request in
            request.url?.path == "/search" ? .feed(Self.bookFeed) : .feed(Self.rootWithSearch)
        }
        let model = LibrarySearchModel(search: LibrarySearch(providers: { [found] }))
        model.start("三體", store: store)
        await model.waitForTesting()
        let match = try #require(model.matches.first)

        let row = IOS17SearchResultTableRow(libraryMatch: match)
        #expect(row.id == match.id)
        #expect(row.content == match.rowContent)
        #expect(row.coverURL == "https://row.library.test/cover.jpg")
        #expect(row.remoteCover != nil)

        // In the tab root's one list (4c-3) the library's book leads its work and keeps this
        // cover request.
        let works = UnifiedSearchModel(sourceURL: { _ in nil })
        await works.update(UnifiedSearchParts(libraries: model.matches), query: "三體")
        let work = try #require(works.rows.first)
        let workRow = IOS17SearchResultTableRow(unified: work, colorScheme: .light, filledCover: { _ in nil })
        #expect(workRow.coverURL == row.coverURL)
        #expect(workRow.remoteCover == row.remoteCover)
    }

    @Test("§16 items 1–2: the shelf, Calibre's EPUB and PDF, an OPDS zh-Hant copy and a source are one 三體 · 劉慈欣; 三體II apart")
    func designAcceptanceRow() async throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let calibre = library("s16-calibre", name: "Calibre", kind: .calibre) { request in
            request.url?.path == "/search" ? .feed(Self.calibreFeed) : .feed(Self.rootWithSearch)
        }
        let opds = library("s16-opds", name: "OPDS", kind: .opds) { request in
            request.url?.path == "/search" ? .feed(Self.hantFeed) : .feed(Self.rootWithSearch)
        }
        let libraries = LibrarySearchModel(search: LibrarySearch(providers: { [calibre, opds] }))
        libraries.start("三體", store: store)
        await libraries.waitForTesting()
        #expect(libraries.matches.count == 3, "Calibre's 三體 (one entry, two formats) and 球狀閃電; OPDS's 三體")

        let copy = ReadingBook(title: "三體", author: "劉慈欣", source: "local", contentFilename: "\(UUID().uuidString).epub")
        let sequel = ReadingBook(title: "三體II：黑暗森林", author: "劉慈欣", source: "local",
                                 contentFilename: "\(UUID().uuidString).epub")
        store.saveReadingBook(copy)
        store.saveReadingBook(sequel)
        // §16 item 9: the shelf as it is, before anything below runs.
        let shelfBefore = store.books
        let entries = ShelfProvider(store: store).items([copy, sequel])
        let isbn = try #require(ExternalIdentifier.normalized(.isbn13, "9787536692930"))
        let shelf = [
            ShelfSearchMatch(book: copy, route: try #require(WorkDetailRoute(entries[0])), identifiers: [isbn], language: "zh-Hans"),
            ShelfSearchMatch(book: sequel, route: try #require(WorkDetailRoute(entries[1]))),
        ]
        let source = SearchBook(name: "三体", author: "刘慈欣", origins: [
            BookOrigin(sourceId: UUID(), sourceName: "來源", bookUrl: "/s16/1", tocUrl: "", coverUrl: "", intro: "",
                       lastChapter: "", wordCount: "", kind: "", runtimeVariables: nil),
        ])
        let works = UnifiedSearchModel(sourceURL: { _ in nil })

        await works.update(UnifiedSearchParts(shelf: shelf, libraries: libraries.matches, sources: [source]), query: "三體")

        let row = try #require(works.rows.first)
        #expect(row.content.title == "三體")
        #expect(row.content.author == "劉慈欣")
        #expect(row.members.count == 4, "the shelf copy, Calibre, OPDS and the source: \(row.members.map(\.title))")
        print("§16 row detail: \(row.content.detail) | spoken: \(row.content.accessibilityLabel)")
        let apart = works.rows.first { $0.content.title == "三體II：黑暗森林" }
        #expect(apart?.members.count == 1, "三體II is its own row")

        // Opening the row: 作品詳情's route and its versions, as `UnifiedSearchDestination` builds them.
        let parts = try #require(row.selection.destination())
        let versions = await ShelfProvider(store: store).versions(of: parts.route, aozora: nil, also: parts.versions)
        #expect(versions.count == 3, "the shelf copy, Calibre and OPDS; the source has no saved source here")
        #expect(store.books == shelfBefore, "§16 item 9: searching and opening the work writes no shelf book")
    }

    // MARK: - Fixtures

    static let rootWithSearch = """
    <feed xmlns="http://www.w3.org/2005/Atom"><id>root</id><title>Root</title>
      <link rel="search" type="application/atom+xml" href="/search?q={searchTerms}"/>
    </feed>
    """

    static let talebookRoot = """
    <feed xmlns="http://www.w3.org/2005/Atom" xmlns:opds="http://opds-spec.org/2010/catalog">
      <title>TaleBook Library</title><id>urn:calibre:main</id>
      <link type="application/atom+xml" rel="search" title="Search" href="/opds/search/{searchTerms}"/>
      <link type="application/atom+xml;type=feed;profile=opds-catalog" rel="start" href="/opds"/>
    </feed>
    """

    static let bookFeed = """
    <feed xmlns="http://www.w3.org/2005/Atom"><id>search</id><title>Search</title>
      <entry>
        <id>urn:isbn:9787536692930</id><title>三體</title><author><name>劉慈欣</name></author>
        <link rel="http://opds-spec.org/image/thumbnail" href="/cover.jpg" type="image/jpeg"/>
        <link rel="http://opds-spec.org/acquisition" href="/book.epub" type="application/epub+zip"/>
      </entry>
    </feed>
    """

    static let firstPageFeed = """
    <feed xmlns="http://www.w3.org/2005/Atom"><id>search-1</id><title>Search</title>
      <link rel="next" type="application/atom+xml" href="/search?page=2"/>
      <entry>
        <id>urn:uuid:11111111-0000-4000-8000-000000000001</id><title>三體</title><author><name>劉慈欣</name></author>
        <link rel="http://opds-spec.org/acquisition" href="/book/1.epub" type="application/epub+zip"/>
      </entry>
    </feed>
    """

    static let secondPageFeed = """
    <feed xmlns="http://www.w3.org/2005/Atom"><id>search-2</id><title>Search</title>
      <entry>
        <id>urn:uuid:11111111-0000-4000-8000-000000000002</id><title>球狀閃電</title><author><name>劉慈欣</name></author>
        <link rel="http://opds-spec.org/acquisition" href="/book/2.epub" type="application/epub+zip"/>
      </entry>
    </feed>
    """

    /// §16's Calibre: 三體 as EPUB and PDF under one `urn:uuid`, with the shelf copy's ISBN; 球狀閃電.
    static let calibreFeed = """
    <feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/"><id>search</id><title>Search</title>
      <entry>
        <id>urn:uuid:5f1c0d2e-0000-4000-8000-000000000016</id><title>三體</title><author><name>劉慈欣</name></author>
        <dc:identifier>urn:isbn:9787536692930</dc:identifier><dc:language>zh-Hans</dc:language>
        <link rel="http://opds-spec.org/acquisition" href="/get/epub/16" type="application/epub+zip"/>
        <link rel="http://opds-spec.org/acquisition" href="/get/pdf/16" type="application/pdf"/>
      </entry>
      <entry>
        <id>urn:uuid:5f1c0d2e-0000-4000-8000-000000000017</id><title>球狀閃電</title><author><name>劉慈欣</name></author>
        <link rel="http://opds-spec.org/acquisition" href="/get/epub/17" type="application/epub+zip"/>
      </entry>
    </feed>
    """

    /// §16's OPDS: 三體 in Traditional Chinese, no ISBN.
    static let hantFeed = """
    <feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/"><id>search</id><title>Search</title>
      <entry>
        <id>urn:uuid:5f1c0d2e-0000-4000-8000-000000000018</id><title>三體</title><author><name>劉慈欣</name></author>
        <dc:language>zh-Hant</dc:language>
        <link rel="http://opds-spec.org/acquisition" href="/book/18.epub" type="application/epub+zip"/>
      </entry>
    </feed>
    """

    static let emptyFeed = #"<feed xmlns="http://www.w3.org/2005/Atom"><id>x</id><title>Empty</title></feed>"#

    private func library(_ host: String, name: String? = nil, kind: RemoteLibraryKind,
                         handler: @escaping (URLRequest) -> LibraryStub.Answer) -> OPDSProvider {
        let root = URL(string: "https://\(host).library.test/root")!
        LibraryStub.setHandler(for: root, handler)
        let connection = OPDSCatalog(name: name ?? host, url: root.absoluteString, kind: kind)
        return OPDSProvider(connection: connection) { OPDSClient(kind: kind, httpClient: LibraryStub.client(base: root)) }
    }

    private func makeStore() throws -> (BookStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LibrarySearch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (BookStore(metadataFileURL: folder.appendingPathComponent("books_meta.json")), folder)
    }
}

// MARK: - Transport stub

/// Answers by host, so each library in a test answers on its own.
private final class LibraryStub: Foundation.URLProtocol {
    enum Answer {
        case feed(String)
        case status(Int, String)
        case fail(URLError)
        /// Never answers, as a server that hangs.
        case never
    }

    typealias Handler = (URLRequest) -> Answer
    private static let lock = NSLock()
    nonisolated(unsafe) private static var byHost: [String: Handler] = [:]

    static func setHandler(for base: URL, _ handler: @escaping Handler) {
        lock.withLock { byHost[base.host ?? ""] = handler }
    }

    static func client(base: URL) -> RemoteLibraryHTTPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LibraryStub.self]
        return RemoteLibraryHTTPClient(baseURL: base, configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.lock.withLock({ Self.byHost[request.url?.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, body, type): (Int, String, String)
        switch handler(request) {
        case .feed(let xml): (status, body, type) = (200, xml, "application/atom+xml")
        case .status(let code, let text): (status, body, type) = (code, text, "text/plain")
        case .fail(let error):
            client?.urlProtocol(self, didFailWithError: error)
            return
        case .never:
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
