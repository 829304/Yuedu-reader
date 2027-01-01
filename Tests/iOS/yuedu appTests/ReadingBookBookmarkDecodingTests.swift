import Foundation
import Testing
@testable import yuedu_app

/// A damaged bookmark is skipped without taking the other bookmarks down with it, and the
/// original shelf file is kept aside before the cleaned copy can replace it.
@Suite("ReadingBook bookmark decoding", .serialized)
struct ReadingBookBookmarkDecodingTests {

    private func makeBookAndBookmarks(isInBookshelf: Bool = true) -> (ReadingBook, Bookmark, Bookmark) {
        let first = Bookmark(
            chapterIndex: 1,
            chapterTitle: "第一章",
            position: CoreTextReadingPosition(spineIndex: 1, charOffset: 12),
            excerpt: "保留的書籤"
        )
        let second = Bookmark(
            chapterIndex: 2,
            chapterTitle: "第二章",
            position: CoreTextReadingPosition(spineIndex: 2, charOffset: 34),
            excerpt: "損壞的書籤"
        )
        var book = ReadingBook(title: "書籤測試", author: "作者", contentFilename: "")
        book.isInBookshelf = isInBookshelf
        book.bookmarks = [first, second]
        return (book, first, second)
    }

    /// Encodes the record and damages one bookmark's required field in the JSON.
    private func corruptedMetadata(for book: ReadingBook) throws -> Data {
        let encoded = try JSONEncoder().encode([book])
        guard var books = try JSONSerialization.jsonObject(with: encoded) as? [[String: Any]],
              books.count == 1,
              var marks = books[0]["bookmarks"] as? [[String: Any]],
              marks.count == 2 else {
            throw CocoaError(.coderInvalidValue)
        }
        marks[1]["chapterIndex"] = "not a number"
        books[0]["bookmarks"] = marks
        return try JSONSerialization.data(withJSONObject: books)
    }

    /// Encodes the record with a `bookmarks` value that is not an array at all.
    private func unreadableBookmarkListMetadata(for book: ReadingBook) throws -> Data {
        let encoded = try JSONEncoder().encode([book])
        guard var books = try JSONSerialization.jsonObject(with: encoded) as? [[String: Any]],
              books.count == 1 else {
            throw CocoaError(.coderInvalidValue)
        }
        books[0]["bookmarks"] = "not an array"
        return try JSONSerialization.data(withJSONObject: books)
    }

    private func decoderRecorder(_ report: BookmarkDecodeReport) -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[BookmarkDecodeReport.userInfoKey] = report
        return decoder
    }

    private func corruptBackupURL(for fileURL: URL) throws -> URL {
        let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey])
        let stamp = Int((values.contentModificationDate ?? Date()).timeIntervalSince1970)
        return fileURL
            .deletingPathExtension()
            .appendingPathExtension("corrupt-\(stamp).json")
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReadingBookBookmarkDecodingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("a corrupt bookmark is skipped while valid bookmarks decode")
    func corruptBookmarkDoesNotDiscardValidSiblings() throws {
        let (book, first, _) = makeBookAndBookmarks()
        let data = try corruptedMetadata(for: book)
        let report = BookmarkDecodeReport()

        let decoded = try decoderRecorder(report).decode([ReadingBook].self, from: data)
        let restored = try #require(decoded.first)

        #expect(restored.bookmarks.map(\.id) == [first.id])
        #expect(restored.bookmarks.first?.position == first.position)
        #expect(report.failureCount == 1)
    }

    @Test("an unreadable bookmark list reports a decode failure instead of looking empty")
    func unreadableBookmarkListReportsFailure() throws {
        let (book, _, _) = makeBookAndBookmarks()
        let data = try unreadableBookmarkListMetadata(for: book)
        let report = BookmarkDecodeReport()

        let decoded = try decoderRecorder(report).decode([ReadingBook].self, from: data)
        let restored = try #require(decoded.first)

        #expect(restored.bookmarks.isEmpty)
        #expect(report.failureCount == 1)
    }

    @Test("saving a loaded book keeps valid bookmarks and the original corrupt file")
    @MainActor
    func savingDoesNotClearValidBookmarks() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadataURL = directory.appendingPathComponent("books_meta.json")
        let (book, first, _) = makeBookAndBookmarks()
        let original = try corruptedMetadata(for: book)
        try original.write(to: metadataURL)
        let backupURL = try corruptBackupURL(for: metadataURL)

        let store = BookStore(metadataFileURL: metadataURL)
        let loaded = try #require(store.readingBook(id: book.id))
        #expect(loaded.bookmarks.map(\.id) == [first.id])
        #expect(try Data(contentsOf: backupURL) == original)

        store.saveReadingBook(loaded)
        store.waitForQueuedWrites()

        let saved = try JSONDecoder().decode([ReadingBook].self, from: Data(contentsOf: metadataURL))
        #expect(saved.first?.bookmarks.map(\.id) == [first.id])
        #expect(try Data(contentsOf: backupURL) == original)
    }

    @Test("an unreadable bookmark list is kept aside instead of silently dropping bookmarks")
    @MainActor
    func unreadableBookmarkListPreservesOriginal() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadataURL = directory.appendingPathComponent("books_meta.json")
        let (book, _, _) = makeBookAndBookmarks()
        let original = try unreadableBookmarkListMetadata(for: book)
        try original.write(to: metadataURL)
        let backupURL = try corruptBackupURL(for: metadataURL)

        let store = BookStore(metadataFileURL: metadataURL)
        let loaded = try #require(store.readingBook(id: book.id))
        #expect(loaded.bookmarks.isEmpty)
        #expect(try Data(contentsOf: backupURL) == original)
    }

    @Test("when the corrupt original cannot be kept aside, saving leaves it untouched")
    @MainActor
    func blockedWhenOriginalCannotBeKeptAside() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadataURL = directory.appendingPathComponent("books_meta.json")
        let (book, first, _) = makeBookAndBookmarks()
        let original = try corruptedMetadata(for: book)
        try original.write(to: metadataURL)
        let backupURL = try corruptBackupURL(for: metadataURL)
        let occupied = Data("occupied".utf8)
        try occupied.write(to: backupURL)

        let store = BookStore(metadataFileURL: metadataURL)
        let loaded = try #require(store.readingBook(id: book.id))
        #expect(loaded.bookmarks.map(\.id) == [first.id])

        store.saveReadingBook(loaded)
        store.waitForQueuedWrites()

        #expect(try Data(contentsOf: metadataURL) == original)
        #expect(try Data(contentsOf: backupURL) == occupied)
    }

    @Test("a corrupt bookmark in the reading-records file also keeps its original aside")
    @MainActor
    func readingRecordsPreserveOriginal() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadataURL = directory.appendingPathComponent("books_meta.json")
        let readingURL = BookStore.readingMetadataFileURL(forShelf: metadataURL)
        let (book, first, _) = makeBookAndBookmarks(isInBookshelf: false)
        let original = try corruptedMetadata(for: book)
        try original.write(to: readingURL)
        let backupURL = try corruptBackupURL(for: readingURL)

        let store = BookStore(metadataFileURL: metadataURL)
        let loaded = try #require(store.readingBook(id: book.id))
        #expect(loaded.bookmarks.map(\.id) == [first.id])
        #expect(try Data(contentsOf: backupURL) == original)
    }
}
