import Foundation
import os

/// The current chapter index each recently opened TXT was prepared with in this process.
///
/// Reopening a shelf book used to decode its `txtChapterCache` JSON and re-hash the chapter
/// index for its identity stamp before the reader could lay out the first page. The disk cache
/// is still the source of truth; an entry is used only while the cache file keeps the same
/// signature, the book file has the same size and fingerprint, and the same chapter rules are
/// active. Anything else falls through to the disk snapshot and its normal migration path.
final class TXTPreparedIndexCache: Sendable {
    static let shared = TXTPreparedIndexCache()

    struct Entry: Sendable {
        let fileSize: Int
        let fingerprint: String
        let encoding: String.Encoding
        let rulesFingerprint: String
        let indexes: [TXTMappedChapterIndex]
        let stamp: String
        let cacheFileSignature: TXTChapterParser.CacheFileSignature
    }

    private struct State: Sendable {
        var entries: [UUID: Entry] = [:]
        /// Least recently used first; at most `capacity` books.
        var order: [UUID] = []
    }

    private let capacity = 4
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    func entry(
        bookId: UUID,
        fileSize: Int,
        fingerprint: String,
        rulesFingerprint: String,
        cacheFileSignature: TXTChapterParser.CacheFileSignature?
    ) -> Entry? {
        guard let cacheFileSignature else { return nil }
        return state.withLock { state in
            guard let entry = state.entries[bookId],
                  entry.cacheFileSignature == cacheFileSignature,
                  entry.fileSize == fileSize,
                  entry.fingerprint == fingerprint,
                  entry.rulesFingerprint == rulesFingerprint else { return nil }
            state.order.removeAll { $0 == bookId }
            state.order.append(bookId)
            return entry
        }
    }

    func store(_ entry: Entry, bookId: UUID) {
        state.withLock { state in
            state.entries[bookId] = entry
            state.order.removeAll { $0 == bookId }
            state.order.append(bookId)
            while state.order.count > capacity {
                let evicted = state.order.removeFirst()
                state.entries[evicted] = nil
            }
        }
    }

    func remove(bookId: UUID) {
        state.withLock { state in
            state.entries[bookId] = nil
            state.order.removeAll { $0 == bookId }
        }
    }
}
