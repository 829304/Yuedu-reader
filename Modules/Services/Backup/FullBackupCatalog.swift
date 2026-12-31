import Foundation

/// The four roots inside the app container that a full backup reads and restores.
///
/// Paths in a manifest are always relative to these roots (`documents/...`,
/// `support/...`, `library/...`), never absolute: the sandbox container path changes
/// with every install and every device.
struct FullBackupLocationRoots: Equatable, Sendable {
    var documents: URL
    var applicationSupport: URL
    var library: URL
    var caches: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]

    static var live: FullBackupLocationRoots {
        FullBackupLocationRoots(
            documents: StorageLocations.documents,
            applicationSupport: StorageLocations.support,
            library: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0],
            caches: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        )
    }
}

struct FullBackupCollectedItem: Sendable {
    let path: String
    let kind: FullBackupManifest.FileKind
    let fileURL: URL?
    let data: Data?
    let size: Int64
    let modifiedAtMillis: Int64?
}

enum FullBackupPathResolver {
    /// Resolves a manifest path to a destination in the current container.
    static func destination(for path: String, roots: FullBackupLocationRoots) throws -> URL {
        guard !path.hasPrefix("/") else { throw FullBackupError.unsafePath }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let root = components.first, components.count >= 2 else {
            throw FullBackupError.unsafePath
        }
        for component in components {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw FullBackupError.unsafePath
            }
        }
        let base: URL
        switch root {
        case "documents": base = roots.documents
        case "support": base = roots.applicationSupport
        case "library": base = roots.library
        case "caches": base = roots.caches
        default: throw FullBackupError.unsafePath
        }
        let relative = components.dropFirst().map(String.init).joined(separator: "/")
        let destination = base.appendingPathComponent(relative, isDirectory: false).standardizedFileURL
        let basePath = base.standardizedFileURL.path
        guard destination.path.hasPrefix(basePath + "/") else {
            throw FullBackupError.unsafePath
        }
        return destination
    }
}

enum FullBackupCatalog {
    // MARK: - Explicit directories/files

    /// Application Support entries the full backup carries. Caches, downloads
    /// (`online_cache`, `manga`, `tts_audio_cache`), diagnostics and other
    /// regenerable or device-local directories intentionally stay out.
    private static let supportFiles = [
        "books_meta.json",
        "books_meta.reading.json",
        "books_meta.reader-settings.json",
        "book_sources.json",
        "book_source_pins.json",
        "txt_toc_rules.json",
        "dict_rules.json",
        "explore_home.json",
        "custom_explore_pages.json",
        "calibre-wireless-device.json",
    ]

    private static let supportRelativeFiles = [
        "ForYou/genres.json",
    ]

    private static let supportDirectories = [
        "books_meta.chapters",
        "reading_position",
        "epub_charoffsets",
        "Modules",
        "Works",
        "Covers",
        "CustomCovers",
        "DefaultCovers",
        "ReaderStyleAssets",
        "ReaderBackgrounds",
        "PageBackgrounds",
        "CardBackgrounds",
        "LaunchImages",
        "ReaderOverlay",
        "HomeConfigurationPhotos",
        "HomeListCardPhotos",
        "AIBookIndexes",
        "AIBookSummaries",
        "AICharacterCards",
        "AICharacterMemory",
        "AIDialogueCast",
        "AITranslations",
        "AIRecommendations",
    ]

    /// Download content under Application Support and Caches, included only when
    /// the user keeps 離線下載內容 in the backup selection.
    private static let downloadSupportDirectories = [
        "online_cache",
        "manga",
        "tts_audio_cache",
    ]
    private static let downloadCacheDirectory = "RemoteLibrary"

    /// Documents assets that always travel, even when personal files are off:
    /// reader fonts and the icons the home and reader chrome reference.
    private static let documentAssetDirectories = [
        "fonts",
        "root-tab-icons",
        "reader-chrome-icons",
    ]

    /// Library-directory files: user-created or durable state that is not
    /// regenerable. `legado_cookies.json` is a secret and joins the encrypted
    /// secrets backup rather than this plain snapshot.
    private static let libraryFiles = [
        "replace_rules.json",
        "rss_sources.json",
        "rss_folders.json",
        "rss_articles.json",
        "rss_article_status.json",
        "rss_feed_metadata.json",
        "reading_stats.json",
        "opds_catalogs.json",
        "CalibreProgress/pending.json",
    ]

    // MARK: - UserDefaults

    /// Keys that are device-local, ephemeral or secret. They never leave the device
    /// in a settings export: a new device generates its own identity and the WebDAV
    /// password lives in Keychain.
    static let excludedDefaultsKeys: Set<String> = [
        "webdav_password",
        "sync_device_id",
        "local_backup_last_date",
        "full_backup_last_date",
        "yd_cache_auto_cleanup_limit_mb",
        "calibre_progress_device_id",
        "download_activity_commands",
        FullBackupPreferences.includePersonalFilesKey,
        FullBackupPreferences.includeDownloadsKey,
        FullBackupPreferences.wifiOnlyKey,
        FullBackupPreferences.autoBackupEnabledKey,
        FullBackupPreferences.scheduleKey,
        FullBackupPreferences.chargingOnlyKey,
        FullBackupPreferences.pendingKey,
        FullBackupPreferences.lastGarbageCollectionDateKey,
    ]

    static func defaultDomainName(bundle: Bundle = .main) -> String {
        bundle.bundleIdentifier ?? "com.829304.yuedureader"
    }

    // MARK: - Collect

    static func collectFileItems(
        roots: FullBackupLocationRoots,
        selection: FullBackupSelection = .all
    ) throws -> [FullBackupCollectedItem] {
        var items: [FullBackupCollectedItem] = []

        for name in supportFiles {
            try appendFile(at: roots.applicationSupport.appendingPathComponent(name, isDirectory: false),
                           virtualPath: "support/" + name, into: &items)
        }
        for relative in supportRelativeFiles {
            try appendFile(at: roots.applicationSupport.appendingPathComponent(relative, isDirectory: false),
                           virtualPath: "support/" + relative, into: &items)
        }
        for name in supportDirectories {
            try appendDirectory(at: roots.applicationSupport.appendingPathComponent(name, isDirectory: true),
                                virtualPrefix: "support/" + name + "/", into: &items)
        }
        for name in libraryFiles {
            try appendFile(at: roots.library.appendingPathComponent(name, isDirectory: false),
                           virtualPath: "library/" + name, into: &items)
        }

        // Documents is user-visible in Files: imported books, fonts, tab icons and
        // reader-chrome icons. Inbox is iOS's transient handoff directory.
        if selection.includePersonalFiles {
            try appendDocuments(at: roots.documents, into: &items)
        } else {
            for name in documentAssetDirectories {
                try appendDirectory(
                    at: roots.documents.appendingPathComponent(name, isDirectory: true),
                    virtualPrefix: "documents/" + name + "/",
                    into: &items
                )
            }
        }

        // Offline chapters, manga pages, synthesized TTS audio and remote-library
        // offline copies are large and optional.
        if selection.includeDownloads {
            for name in downloadSupportDirectories {
                try appendDirectory(
                    at: roots.applicationSupport.appendingPathComponent(name, isDirectory: true),
                    virtualPrefix: "support/" + name + "/",
                    into: &items
                )
            }
            try appendDirectory(
                at: roots.caches.appendingPathComponent(downloadCacheDirectory, isDirectory: true),
                virtualPrefix: "caches/" + downloadCacheDirectory + "/",
                into: &items
            )
        }
        return sorted(items)
    }

    private static func appendDocuments(
        at root: URL,
        into items: inout [FullBackupCollectedItem]
    ) throws {
        let fileManager = FileManager.default
        let documentsRoot = root.standardizedFileURL
        guard fileManager.fileExists(atPath: documentsRoot.path) else { return }
        let resourceKeys: [URLResourceKey] = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            .contentModificationDateKey,
        ]
        guard let enumerator = fileManager.enumerator(
            at: documentsRoot,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles]
        ) else { return }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: Set(resourceKeys))
            if values.isDirectory == true {
                if url.deletingLastPathComponent().standardizedFileURL == documentsRoot,
                   url.lastPathComponent == "Inbox" {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let relative = relativePath(of: url, under: documentsRoot) else { continue }
            items.append(makeFileItem(
                url: url,
                path: "documents/" + relative,
                size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate
            ))
        }
    }

    static func generatedSecretsItem(data: Data) -> FullBackupCollectedItem {
        FullBackupCollectedItem(
            path: FullBackupConstants.secretsPath,
            kind: .secrets,
            fileURL: nil,
            data: data,
            size: Int64(data.count),
            modifiedAtMillis: nil
        )
    }

    static func generatedDefaultsItem(data: Data) -> FullBackupCollectedItem {
        FullBackupCollectedItem(
            path: FullBackupConstants.defaultsPath,
            kind: .defaultsPList,
            fileURL: nil,
            data: data,
            size: Int64(data.count),
            modifiedAtMillis: nil
        )
    }

    /// Deterministic XML plist of the app's persisted `UserDefaults` values.
    static func captureDefaultsData(
        defaults: UserDefaults = .standard,
        domainName: String? = nil
    ) throws -> Data {
        let domain = domainName ?? defaultDomainName()
        let raw = defaults.persistentDomain(forName: domain) ?? [:]
        var filtered: [String: Any] = [:]
        for (key, value) in raw where !excludedDefaultsKeys.contains(key) {
            filtered[key] = value
        }
        do {
            return try PropertyListSerialization.data(
                fromPropertyList: filtered, format: .xml, options: 0
            )
        } catch {
            AppLogger.error("Full backup: settings export failed", error: error)
            throw FullBackupError.invalidManifest
        }
    }

    /// Checks that `data` is a settings snapshot before a restore touches anything.
    static func validateDefaultsData(_ data: Data) throws {
        do {
            let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            guard object is [String: Any] else { throw FullBackupError.invalidManifest }
        } catch let error as FullBackupError {
            throw error
        } catch {
            AppLogger.error("Full backup: settings snapshot is not a property list", error: error)
            throw FullBackupError.invalidManifest
        }
    }

    /// Replaces the app's persisted settings with a snapshot's settings, leaving
    /// device-local and secret keys as they are on this device.
    static func restoreDefaultsData(
        _ data: Data,
        defaults: UserDefaults = .standard,
        domainName: String? = nil
    ) throws {
        try validateDefaultsData(data)
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            AppLogger.error("Full backup: settings snapshot is not a property list", error: error)
            throw FullBackupError.invalidManifest
        }
        guard let snapshot = object as? [String: Any] else {
            throw FullBackupError.invalidManifest
        }
        let domain = domainName ?? defaultDomainName()
        if let existing = defaults.persistentDomain(forName: domain) {
            for key in existing.keys where !excludedDefaultsKeys.contains(key) {
                defaults.removeObject(forKey: key)
            }
        }
        for (key, value) in snapshot where !key.isEmpty && !excludedDefaultsKeys.contains(key) {
            defaults.set(value, forKey: key)
        }
    }

    // MARK: - Walking

    private static func appendFile(
        at url: URL,
        virtualPath: String,
        into items: inout [FullBackupCollectedItem]
    ) throws {
        let standardized = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path) else { return }
        let values = try standardized.resourceValues(forKeys: [
            .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
        ])
        guard values.isRegularFile == true else { return }
        items.append(makeFileItem(
            url: standardized,
            path: virtualPath,
            size: Int64(values.fileSize ?? 0),
            modified: values.contentModificationDate
        ))
    }

    private static func appendDirectory(
        at directory: URL,
        virtualPrefix: String,
        into items: inout [FullBackupCollectedItem]
    ) throws {
        let root = directory.standardizedFileURL
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let relative = relativePath(of: url, under: root) else { continue }
            items.append(makeFileItem(
                url: url,
                path: virtualPrefix + relative,
                size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate
            ))
        }
    }

    private static func relativePath(of url: URL, under root: URL) -> String? {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { return nil }
        return String(path.dropFirst(rootPath.count + 1))
    }

    private static func makeFileItem(
        url: URL,
        path: String,
        size: Int64,
        modified: Date?
    ) -> FullBackupCollectedItem {
        FullBackupCollectedItem(
            path: path,
            kind: .file,
            fileURL: url,
            data: nil,
            size: size,
            modifiedAtMillis: modified.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        )
    }

    private static func sorted(_ items: [FullBackupCollectedItem]) -> [FullBackupCollectedItem] {
        items.sorted { $0.path < $1.path }
    }
}
