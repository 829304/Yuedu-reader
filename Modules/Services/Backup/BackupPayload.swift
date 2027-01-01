import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// One local backup, as named files: a zip whose entries are these names
/// (`LocalBackupArchive`). The full-device WebDAV backup has its own snapshot format under
/// `/yuedu/full/v2/`.
///
/// Every file is built from, and restored through, the entry its store already offers
/// (the 匯出閱讀設定 and 導出主題 packages), so there is one way in and out of each store.
/// What is absent from a backup is left as it is here: a backup made before a file existed
/// restores none of it.
enum BackupPayload {
    enum FileName {
        static let bookSources = "book_sources.json"
        static let opdsCatalogs = "opds_catalogs.json"
        static let books = "books.json"
        static let replaceRules = "replace_rules.json"
        static let modules = "modules.json"
        static let home = "explore_home.json"
        static let homePhotos = "explore_home_photos.json"
        static let exploreSettings = "explore_settings.json"
        /// Every book's `(spineIndex, charOffset)` (`ReadingPositionSyncItem`).
        static let readingPositions = "reading_positions.json"
        /// The 匯出閱讀設定 package (`ReaderSettingsBundle`): the reading setup with the fonts
        /// and saved reading backgrounds it wears.
        static let readerSettings = "reader_settings.yuedustyle"
        /// The 導出主題 package (`AppearanceCustomizationBundle`): themes, page backgrounds,
        /// tab icons, launch images.
        static let appearance = "appearance.yuedustyle"
        static let manifest = "manifest.json"

        /// Every file a restore reads, in the order `apply` puts them in.
        static let restorable = [
            bookSources, opdsCatalogs, books, replaceRules, modules, home, homePhotos,
            exploreSettings, readingPositions, appearance, readerSettings,
        ]
        static let all = restorable + [manifest]
    }

    /// The manifest a local backup carries: which device made it and when.
    struct Manifest: Codable {
        var deviceId: String
        var deviceName: String
        var backupDate: Date
        var appVersion: String
    }

    /// Unique per-device id, made on first use. Full backup and local backups share the key,
    /// so an existing installation keeps the id its earlier backups carry.
    nonisolated static var deviceId: String {
        let key = "sync_device_id"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    // MARK: - Collect

    /// This device's data as backup files, the manifest included.
    ///
    /// - Parameter includesCustomization: whether the reading setup and the customised look
    ///   go in, with their pictures and fonts.
    ///
    /// A file not made yet (no sources installed, no home) is not in the result; a file that
    /// exists and cannot be read throws, so a backup never reports success without it.
    static func collect(includesCustomization: Bool) async throws -> [String: Data] {
        var files: [String: Data] = [:]

        // Once the library is read and its saves are in the file. One that did not decode would
        // replace the good one an earlier backup holds.
        _ = try await BookSourceStore.shared.loadedSnapshot()
        guard !BookSourceStore.shared.contentsWereLost else {
            throw BookSourceStore.ImportError.libraryUnreadable
        }
        files[FileName.bookSources] = try contentsIfPresent(StorageLocations.bookSourcesFile)
        files[FileName.opdsCatalogs] = try contentsIfPresent(opdsCatalogsFile)

        // After the saves already queued for the shelf have landed. Only shelf records and
        // their versions leave the device.
        await BookStore.queuedWritesLanded()
        if let data = try contentsIfPresent(StorageLocations.booksMetadataFile) {
            let readingFile = BookStore.readingMetadataFileURL(forShelf: StorageLocations.booksMetadataFile)
            files[FileName.books] = try bookshelfBackupData(from: data, readingData: contentsIfPresent(readingFile))
        }

        files[FileName.replaceRules] = try contentsIfPresent(replaceRulesFile)

        let (library, home, fillOrder, aggregation) = await MainActor.run {
            (RuleModuleLibrary.shared, HomePageStore.shared, MetadataFillOrderStore.shared, AggregationSettingsStore.shared)
        }
        files[FileName.modules] = try await WebDAVLibraryExtras.modulesData(library: library)
        files[FileName.home] = try await WebDAVLibraryExtras.homeData(home: home)
        files[FileName.homePhotos] = try await WebDAVLibraryExtras.homePhotosData(home: home)
        files[FileName.exploreSettings] = try await WebDAVLibraryExtras.settingsData(fillOrder: fillOrder, aggregation: aggregation)

        let positions = JSONFileReadingPositionStore().syncItems().map(\.item)
        files[FileName.readingPositions] = try encoder.encode(positions)

        if includesCustomization {
            files[FileName.readerSettings] = try await readerSettingsPackage()
            files[FileName.appearance] = try await appearancePackage()
        }

        files[FileName.manifest] = try encoder.encode(await manifest())
        return files
    }

    /// Only explicit shelf records, the versions kept beside them (`ReadingBook.versionOf`) and
    /// durable metadata leave this device. The books only read and automatic cache pointers are
    /// never backup data.
    ///
    /// - Parameter readingData: the records off the shelf, where the versions are.
    nonisolated static func bookshelfBackupData(from data: Data, readingData: Data? = nil) throws -> Data {
        let decoder = JSONDecoder()
        let books = try decoder.decode([ReadingBook].self, from: data)
            + (readingData.map { try decoder.decode([ReadingBook].self, from: $0) } ?? [])
        return try JSONEncoder().encode(books.filter { $0.isInBookshelf || $0.versionOf != nil }.map { $0.strippedForSync() })
    }

    /// The manifest a local backup carries: which device made it and when.
    static func manifest() async -> Manifest {
        let deviceName = await MainActor.run { PlatformApp.deviceName }
        return Manifest(
            deviceId: deviceId,
            deviceName: deviceName,
            backupDate: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        )
    }

    /// The bytes 匯出閱讀設定 writes, through the same snapshot and package it uses.
    private static func readerSettingsPackage() async throws -> Data {
        let inputs = await MainActor.run { ReaderSettingsExportSnapshot.make() }
        let url = try await ReaderSettingsExportFile.write(inputs, named: "reader-settings-backup-\(UUID().uuidString)")
        defer { removeTemporaryFile(url) }
        return try Data(contentsOf: url)
    }

    /// The bytes 導出主題 shares, through the same snapshot and package it uses; nil when
    /// nothing of the look has been customised.
    ///
    /// The bundle is built on the main actor, where its snapshot lives (the snapshot is not
    /// `Sendable`): that reads the look's pictures from disk there, once, for a backup the
    /// reader asked for and is watching.
    private static func appearancePackage() async throws -> Data? {
        let built: (bundle: AppearanceCustomizationBundle, assetIDs: [UUID])? = await MainActor.run {
            let snapshot = GlobalSettings.shared.appearanceCustomizationSnapshot()
            guard !snapshot.isEmpty else { return nil }
            return (AppearanceCustomizationBundle(snapshot: snapshot), snapshot.readerStyleAssetIDs)
        }
        guard let built else { return nil }
        let payload = try ReaderStylePackagePayload.encode(built.bundle, kind: .appearance, assetIDs: built.assetIDs)
        return try await ReaderStylePackage.export(payload, assetStore: .shared)
    }

    // MARK: - Apply

    /// Puts a backup's files in place of this device's, in `FileName.restorable`'s order, and
    /// reloads each store so the change shows without a relaunch.
    ///
    /// Every file is decoded before it replaces anything of its store: a file that does not
    /// decode throws and leaves that store as it was. Stores restored before it stay restored.
    ///
    /// - Parameter bookStore: the live shelf. The backup's shelf is merged into it through
    ///   `BookStore.snapshotForSync`: the books only read here and what each device keeps for
    ///   itself (downloads, update badges) stay. Nil before the app has bound one, when the
    ///   file is written for the next launch to read.
    /// - Parameter opdsCatalogs: the remote-library connection store to reload; nil uses the
    ///   app's shared store. Tests pass their own so they touch no real connections.
    static func apply(
        _ files: [String: Data],
        bookStore: BookStore?,
        opdsCatalogs: OPDSCatalogStore? = nil
    ) async throws {
        let stores = await MainActor.run { Stores.shared }
        let decoder = JSONDecoder()
        let sources = try files[FileName.bookSources].map { try decoder.decode([BookSource].self, from: $0) }
        if let data = files[FileName.opdsCatalogs] {
            _ = try decoder.decode([OPDSCatalog].self, from: data)
        }
        let books = try files[FileName.books].map { try decoder.decode([ReadingBook].self, from: $0) }
        let rules = try files[FileName.replaceRules].map { try decoder.decode([ReplaceRule].self, from: $0) }

        if let sources {
            try await stores.sources.restoreLibrary(sources)
        }
        if let data = files[FileName.opdsCatalogs] {
            try await MainActor.run {
                try (opdsCatalogs ?? .shared).restore(fromBackup: data)
            }
        }

        if let books {
            if let bookStore {
                try await restoreShelf(books, into: bookStore)
            } else if let data = files[FileName.books] {
                try data.write(to: StorageLocations.booksMetadataFile, options: .atomic)
            }
            // A legacy UserDefaults entry from before the file migration.
            UserDefaults.standard.removeObject(forKey: "yd_books_meta")
        }

        if let rules, let data = files[FileName.replaceRules] {
            try await MainActor.run {
                try data.write(to: replaceRulesFile, options: .atomic)
                ReplaceRuleStore.shared.reloadFromDisk()
            }
        }

        if let data = files[FileName.modules] {
            try await WebDAVLibraryExtras.restoreModules(data, library: stores.library, repositories: stores.repositories)
        }
        // The photos are those of what the restored home holds, so only after it.
        if let data = files[FileName.home] {
            let photos = files[FileName.homePhotos]
            let isRestored = try await MainActor.run {
                try stores.home.restore(fromBackup: data)
            }
            if isRestored, let photos {
                try await WebDAVLibraryExtras.restoreHomePhotos(photos, home: stores.home)
            }
        }
        if let data = files[FileName.exploreSettings] {
            try await WebDAVLibraryExtras.restoreSettings(data, fillOrder: stores.fillOrder, aggregation: stores.aggregation)
        }

        // After the shelf, so the books they belong to are held.
        if let data = files[FileName.readingPositions] {
            let items = try decoder.decode([ReadingPositionSyncItem].self, from: data)
            let written = JSONFileReadingPositionStore().applySyncItems(items)
            AppLogger.sync("⟐ backup restore: \(written) reading positions written", level: .notice)
        }

        // The look first: selecting its theme can wear that theme's reading setup, which the
        // backup's own reading setup then replaces, as it was on the device that made it.
        if let data = files[FileName.appearance] {
            try await restoreAppearance(data)
        }
        if let data = files[FileName.readerSettings] {
            try await restoreReaderSettings(data)
        }
    }

    /// The stores a local backup restores into.
    private struct Stores: Sendable {
        let sources: BookSourceStore
        let library: RuleModuleLibrary
        var repositories = RuleModuleRepositoryStore()
        let home: HomePageStore
        let fillOrder: MetadataFillOrderStore
        let aggregation: AggregationSettingsStore

        @MainActor static var shared: Stores {
            Stores(sources: .shared, library: .shared, home: .shared, fillOrder: .shared, aggregation: .shared)
        }
    }

    /// A backup made before 2026-12-25 left out the versions kept beside a book, and the merge
    /// reads a version not in it as deleted: from one that holds none, those of the books it
    /// does hold stay.
    ///
    /// The book on the shelf here is one of those too where a 換源 since the backup moved the
    /// shelf to it: the backup puts back the copy switched from, and the one read since stays
    /// beside it with the other versions, as 換源 back would leave them.
    static func keepingVersions(of held: [ReadingBook], in backup: [ReadingBook]) -> [ReadingBook] {
        guard !backup.contains(where: { $0.versionOf != nil }) else { return backup }
        let restored = Set(backup.map(\.id))
        // The backup's copy of each work, by the book the shelf shows for it here.
        var shelfIDs = Dictionary(uniqueKeysWithValues: restored.map { ($0, $0) })
        for book in held where restored.contains(book.id) {
            if let shown = book.versionOf, shelfIDs[shown] == nil { shelfIDs[shown] = book.id }
        }
        return backup + held.compactMap { book in
            guard !restored.contains(book.id), let shelfID = shelfIDs[book.versionOf ?? book.id] else { return nil }
            var version = book
            version.versionOf = shelfID
            return version
        }
    }

    /// The backup's shelf in place of this one, through the merge the iCloud sync applies.
    /// The merge is refused when the shelf moved while it was encoded (a page turn, a
    /// narrated paragraph); it is then made again from the shelf as it is now.
    private static func restoreShelf(_ books: [ReadingBook], into store: BookStore) async throws {
        for _ in 0..<3 {
            let (held, revision) = await MainActor.run { (store.syncedBooks, store.mutationRevision) }
            let incoming = keepingVersions(of: held, in: books)
            // Nil when the shelf moved since.
            guard let snapshot = await MainActor.run(body: { store.snapshotForSync(incoming, expectedMutationRevision: revision) }) else { continue }
            let prepared = try await BookStore.encodeSyncSnapshot(snapshot)
            let applied = await MainActor.run { store.applySyncSnapshot(prepared) }
            if applied { return }
            AppLogger.sync("⟐ backup restore: shelf moved during the merge (revision \(revision)); merging again", level: .notice)
        }
        throw BackupError.shelfBusy
    }

    /// Through 導入主題's own entry, as if the reader had imported the file.
    @MainActor
    private static func restoreAppearance(_ data: Data) async throws {
        try await GlobalSettings.shared.importAppearanceCustomizationPackage(from: data)
    }

    /// Through 匯入閱讀設定's own entry, which reads a package from a file.
    @MainActor
    private static func restoreReaderSettings(_ data: Data) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reader-settings-restore-\(UUID().uuidString).yuedustyle", isDirectory: false)
        try data.write(to: url, options: .atomic)
        defer { removeTemporaryFile(url) }
        let plan = try await ReaderSettingsImportService.loadReaderSettings(from: url)
        try ReaderSettingsImportService.apply(plan)
    }

    // MARK: - Helpers

    private static var libraryDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    }

    private static var replaceRulesFile: URL {
        libraryDirectory.appendingPathComponent("replace_rules.json")
    }

    private static var opdsCatalogsFile: URL {
        libraryDirectory.appendingPathComponent(FileName.opdsCatalogs)
    }

    /// The file's bytes, or nil when there is no file yet. A file that exists and cannot be
    /// read throws.
    private static func contentsIfPresent(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    static func removeTemporaryFile(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            AppLogger.error("⟐ backup: temporary file not removed", error: error, context: ["file": url.lastPathComponent])
        }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

enum BackupError: LocalizedError {
    /// The picked file is not a backup this app made.
    case notABackup
    /// The shelf kept changing while a restore merged into it.
    case shelfBusy
    /// The archive expands past what a backup can hold.
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .notABackup: return localized("LocalBackup.Error.NotABackup")
        case .shelfBusy: return localized("LocalBackup.Error.ShelfBusy")
        case .tooLarge: return localized("LocalBackup.Error.TooLarge")
        }
    }
}
