import Foundation
import Testing
@testable import yuedu_app

@Suite("Widget data sync", .serialized)
@MainActor
struct BookStoreWidgetSyncTests {
    private struct DefaultsSuite {
        let defaults: UserDefaults
        let name: String

        func cleanUp() {
            defaults.removePersistentDomain(forName: name)
        }
    }

    private func makeDefaults() throws -> DefaultsSuite {
        let name = "BookStoreWidgetSyncTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        return DefaultsSuite(defaults: defaults, name: name)
    }

    private func makeBook(
        title: String,
        added: Date,
        lastOpened: Date?,
        position: Double
    ) -> ReadingBook {
        var book = ReadingBook(title: title, author: "Author", contentFilename: "\(title).epub")
        book.addedDate = added
        book.lastOpenedDate = lastOpened
        book.currentPosition = position
        book.coverImagePath = "\(title)_cover.jpg"
        return book
    }

    private func decodeEntry(_ defaults: UserDefaults) throws -> WidgetBookProgress {
        let data = try #require(defaults.data(forKey: BookStore.widgetDataKey))
        return try JSONDecoder().decode(WidgetBookProgress.self, from: data)
    }

    @Test("writes the latest book and skips unchanged payloads")
    func writesOnlyWhenPublishedPayloadChanges() throws {
        let suite = try makeDefaults()
        defer { suite.cleanUp() }
        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 2_000)
        let older = makeBook(title: "Older", added: t0, lastOpened: t1, position: 0.5)
        let latest = makeBook(title: "Latest", added: t1, lastOpened: t0 + 2_000, position: 0.6)
        var reloads = 0

        BookStore.writeWidgetData(books: [older, latest], defaults: suite.defaults) { reloads += 1 }
        #expect(reloads == 1)
        let firstData = try #require(suite.defaults.data(forKey: BookStore.widgetDataKey))
        let firstEntry = try decodeEntry(suite.defaults)
        #expect(firstEntry.title == "Latest")
        #expect(firstEntry.progress == 0.6)
        #expect(firstEntry.coverImagePath == "Latest_cover.jpg")

        // Same published book/progress: no write and no widget reload.
        BookStore.writeWidgetData(books: [older, latest], defaults: suite.defaults) { reloads += 1 }
        #expect(reloads == 1)
        #expect(suite.defaults.data(forKey: BookStore.widgetDataKey) == firstData)

        // A change to a non-selected book is not published to the widget.
        var olderChanged = older
        olderChanged.currentPosition = 0.9
        BookStore.writeWidgetData(books: [olderChanged, latest], defaults: suite.defaults) { reloads += 1 }
        #expect(reloads == 1)
        #expect(suite.defaults.data(forKey: BookStore.widgetDataKey) == firstData)

        // A change to the selected book is published once.
        var latestChanged = latest
        latestChanged.currentPosition = 0.75
        BookStore.writeWidgetData(books: [olderChanged, latestChanged], defaults: suite.defaults) { reloads += 1 }
        #expect(reloads == 2)
        #expect(try decodeEntry(suite.defaults).progress == 0.75)
    }

    @Test("falls back to added date and keeps the first book on a tie")
    func picksLatestByOpeningOrAddedDateWithStableTies() throws {
        let suite = try makeDefaults()
        defer { suite.cleanUp() }
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)
        let fallback = makeBook(title: "AddedRecently", added: t3, lastOpened: nil, position: 0.2)
        let openedEarlier = makeBook(title: "OpenedEarlier", added: t1, lastOpened: t2, position: 0.4)
        var reloads = 0

        BookStore.writeWidgetData(books: [openedEarlier, fallback], defaults: suite.defaults) { reloads += 1 }
        #expect(try decodeEntry(suite.defaults).title == "AddedRecently")

        let first = makeBook(title: "First", added: t1, lastOpened: t3, position: 0.3)
        let second = makeBook(title: "Second", added: t1, lastOpened: t3, position: 0.4)
        BookStore.writeWidgetData(books: [first, second], defaults: suite.defaults) { reloads += 1 }
        #expect(try decodeEntry(suite.defaults).title == "First")
        BookStore.writeWidgetData(books: [second, first], defaults: suite.defaults) { reloads += 1 }
        #expect(try decodeEntry(suite.defaults).title == "Second")
        #expect(reloads == 3)
    }

    @Test("an empty shelf removes stored data and ignores repeated empties")
    func emptyShelfRemovesStoredPayload() throws {
        let suite = try makeDefaults()
        defer { suite.cleanUp() }
        var reloads = 0

        BookStore.writeWidgetData(books: [], defaults: suite.defaults) { reloads += 1 }
        #expect(reloads == 0)
        #expect(suite.defaults.object(forKey: BookStore.widgetDataKey) == nil)

        let book = makeBook(
            title: "Only",
            added: Date(timeIntervalSince1970: 1_000),
            lastOpened: Date(timeIntervalSince1970: 2_000),
            position: 0.5
        )
        BookStore.writeWidgetData(books: [book], defaults: suite.defaults) { reloads += 1 }
        #expect(reloads == 1)

        BookStore.writeWidgetData(books: [], defaults: suite.defaults) { reloads += 1 }
        #expect(reloads == 2)
        #expect(suite.defaults.object(forKey: BookStore.widgetDataKey) == nil)
        BookStore.writeWidgetData(books: [], defaults: suite.defaults) { reloads += 1 }
        #expect(reloads == 2)
    }
}
