import Foundation

/// Flushes and waits for the stores whose files a full backup reads directly from disk.
///
/// The shelf and book-source stores persist asynchronously; a backup started while an
/// edit is still debounced or queued must wait for that edit to land first. The main
/// book store registers itself at launch so manual and automatic backups share the same
/// flush path.
@MainActor
enum FullBackupLocalWrites {
    private static weak var bookStore: BookStore?

    static func bind(bookStore: BookStore?) {
        self.bookStore = bookStore
    }

    /// Queues a debounced shelf save, flushes pending source writes, and waits until both
    /// stores' persistence queues have drained.
    static func waitUntilLanded() async throws {
        bookStore?.flushPendingMetadataSave()
        BookSourceStore.shared.flushPendingWrites()
        try await BookSourceStore.shared.writesLanded()
        await BookStore.queuedWritesLanded()
    }
}
