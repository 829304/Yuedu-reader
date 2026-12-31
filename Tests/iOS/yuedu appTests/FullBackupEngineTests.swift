import Foundation
import Network
import os
import Testing
@testable import yuedu_app

@Suite("Full backup engine", .serialized)
struct FullBackupEngineTests {
    @Test("full backup round-trips files and settings, skips unchanged data, and restores incrementally")
    func roundTripAndIncremental() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let first = try makeRoots()
        defer { try? FileManager.default.removeItem(at: first.root) }
        let second = try makeRoots()
        defer { try? FileManager.default.removeItem(at: second.root) }

        let suite = "full-backup-roundtrip-\(UUID().uuidString)"
        let sourceDefaults = try #require(UserDefaults(suiteName: suite))
        defer { sourceDefaults.removePersistentDomain(forName: suite) }
        sourceDefaults.set(22, forKey: "yd_reader_font_size")
        sourceDefaults.set(Data("history".utf8), forKey: "browseHistory.v1")
        sourceDefaults.set("plain-secret", forKey: "webdav_password")
        sourceDefaults.set("device-local", forKey: "sync_device_id")
        sourceDefaults.set(Date(timeIntervalSince1970: 1_700_000_000), forKey: "full_backup_last_date")

        let book = try write("book-content", to: first.roots.documents.appendingPathComponent("book.epub"))
        try write("font-data", to: first.roots.documents.appendingPathComponent("fonts/font.ttf"))
        try write("tab-icon", to: first.roots.documents.appendingPathComponent("root-tab-icons/icon.png"))
        try write("transient", to: first.roots.documents.appendingPathComponent("Inbox/pending.txt"))
        try write("{}", to: first.roots.applicationSupport.appendingPathComponent("books_meta.json"))
        try write("off-shelf-reading", to: first.roots.applicationSupport.appendingPathComponent("books_meta.reading.json"))
        try write(#"{"deviceInfo":{"device_store_uuid":"wireless-device"},"books":[]}"#,
                  to: first.roots.applicationSupport.appendingPathComponent("calibre-wireless-device.json"))
        try write("[]", to: first.roots.applicationSupport.appendingPathComponent("reading_position/\(UUID().uuidString).json"))
        try write("cover", to: first.roots.applicationSupport.appendingPathComponent("Covers/cover.jpg"))
        try write("known", to: first.roots.applicationSupport.appendingPathComponent("DefaultCovers/default.jpg"))
        try write("{}", to: first.roots.applicationSupport.appendingPathComponent("Works/index.json"))
        try write("{}", to: first.roots.library.appendingPathComponent("replace_rules.json"))
        try write("[]", to: first.roots.library.appendingPathComponent("rss_sources.json"))
        try write("[]", to: first.roots.library.appendingPathComponent("reading_stats.json"))
        try write("pending-progress", to: first.roots.library.appendingPathComponent("CalibreProgress/pending.json"))

        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)",
            username: "reader",
            password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-1",
            deviceName: "Test iPhone",
            appVersion: "3.0.9",
            appBuild: "23"
        )
        let stateSuite = "full-backup-roundtrip-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let engine = FullBackupEngine(roots: first.roots, stateStore: FullBackupStateStore(defaults: stateDefaults))
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: sourceDefaults, domainName: suite
        )
        let defaultsPlist = try #require(
            try PropertyListSerialization.propertyList(
                from: defaultsData, options: [], format: nil
            ) as? [String: Any]
        )
        #expect(defaultsPlist["webdav_password"] == nil)
        #expect(defaultsPlist["sync_device_id"] == nil)
        #expect(defaultsPlist["full_backup_last_date"] == nil)
        #expect((defaultsPlist["yd_reader_font_size"] as? NSNumber)?.intValue == 22)
        #expect(defaultsPlist["browseHistory.v1"] as? Data == Data("history".utf8))

        let firstSummary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(firstSummary.deviceId == "test-device-1")
        #expect(firstSummary.fileCount > 0)
        #expect(server.requestCount(method: "PUT") > 0)
        let firstPutCount = server.requestCount(method: "PUT")
        let firstMKCOLCount = server.requestCount(method: "MKCOL")
        let firstObjectListings = server.requestPaths(method: "PROPFIND").filter {
            $0 == FullBackupConstants.objectsDirectory
        }.count
        #expect(firstMKCOLCount == 7,
                "a fresh backup creates the shared tree top-down with one MKCOL per directory")
        #expect(firstObjectListings == 1, "first backup only lists objects before uploading")

        let listed = try await engine.snapshots(connection: connection)
        #expect(listed.map(\.snapshotId) == [firstSummary.snapshotId])
        #expect(listed.first?.deviceName == "Test iPhone")

        // Unchanged data writes no new manifest or objects at all.
        let unchangedSummary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(unchangedSummary.snapshotId == firstSummary.snapshotId)
        #expect(server.requestCount(method: "PUT") == firstPutCount)
        #expect(server.requestCount(method: "MKCOL") == firstMKCOLCount)

        // One changed file uploads only its new object, the manifest and the pointer.
        try write("book-content-updated", to: book)
        let changedSummary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(changedSummary.snapshotId != firstSummary.snapshotId)
        #expect(server.requestCount(method: "PUT") == firstPutCount + 3)
        #expect(server.requestCount(method: "MKCOL") == firstMKCOLCount,
                "an existing device does not recreate its directories")
        let changedObjectListings = server.requestPaths(method: "PROPFIND").filter {
            $0 == FullBackupConstants.objectsDirectory
        }.count
        #expect(changedObjectListings == firstObjectListings + 1,
                "incremental backup skips the pre-scan object listing; only cleanup lists objects")

        let targetEngine = FullBackupEngine(roots: second.roots)
        let staged = try await targetEngine.stageRestore(
            connection: connection, summary: changedSummary
        )
        #expect(staged.snapshotId == changedSummary.snapshotId)

        let targetSuite = "full-backup-target-\(UUID().uuidString)"
        let targetDefaults = try #require(UserDefaults(suiteName: targetSuite))
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }
        targetDefaults.set("keep-local-secret", forKey: "webdav_password")
        targetDefaults.set("target-device", forKey: "sync_device_id")
        targetDefaults.set(999, forKey: "yd_reader_font_size")

        let applied = try FullBackupRestoreBootstrap.applyPendingRestore(
            roots: second.roots, defaults: targetDefaults, defaultsDomainName: targetSuite
        )
        #expect(applied)
        #expect(!FileManager.default.fileExists(
            atPath: FullBackupRestoreStore.pendingURL(roots: second.roots).path
        ))
        #expect(try String(contentsOf: second.roots.documents.appendingPathComponent("book.epub"), encoding: .utf8)
            == "book-content-updated")
        #expect(try String(contentsOf: second.roots.documents.appendingPathComponent("fonts/font.ttf"), encoding: .utf8)
            == "font-data")
        #expect(try String(contentsOf: second.roots.documents.appendingPathComponent("root-tab-icons/icon.png"), encoding: .utf8)
            == "tab-icon")
        #expect(!FileManager.default.fileExists(
            atPath: second.roots.documents.appendingPathComponent("Inbox/pending.txt").path
        ))
        #expect(try String(contentsOf: second.roots.applicationSupport.appendingPathComponent("Covers/cover.jpg"), encoding: .utf8)
            == "cover")
        #expect(try String(contentsOf: second.roots.applicationSupport.appendingPathComponent("books_meta.reading.json"), encoding: .utf8)
            == "off-shelf-reading")
        #expect(try String(contentsOf: second.roots.applicationSupport.appendingPathComponent("calibre-wireless-device.json"), encoding: .utf8)
            == #"{"deviceInfo":{"device_store_uuid":"wireless-device"},"books":[]}"#)
        #expect(try String(contentsOf: second.roots.library.appendingPathComponent("CalibreProgress/pending.json"), encoding: .utf8)
            == "pending-progress")
        #expect(try String(contentsOf: second.roots.library.appendingPathComponent("reading_stats.json"), encoding: .utf8)
            == "[]")
        #expect(targetDefaults.string(forKey: "webdav_password") == "keep-local-secret")
        #expect(targetDefaults.string(forKey: "sync_device_id") == "target-device")
        #expect(targetDefaults.integer(forKey: "yd_reader_font_size") == 22)
        #expect(targetDefaults.data(forKey: "browseHistory.v1") == Data("history".utf8))
    }

    @Test("a corrupt object rejects the restore before any local file changes")
    func corruptObjectRejectsRestore() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let source = try makeRoots()
        defer { try? FileManager.default.removeItem(at: source.root) }
        try write("book-content", to: source.roots.documents.appendingPathComponent("book.epub"))
        let suite = "full-backup-corrupt-\(UUID().uuidString)"
        let sourceDefaults = try #require(UserDefaults(suiteName: suite))
        defer { sourceDefaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: sourceDefaults, domainName: suite
        )
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-corrupt", deviceName: "Test iPhone",
            appVersion: "3.0.9", appBuild: "23"
        )
        let engine = FullBackupEngine(roots: source.roots)
        let summary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        let sha = FullBackupDigest.sha256Hex(Data("book-content".utf8))
        server.setFile(
            path: "/yuedu/full/v2/objects/\(sha)",
            data: Data("corrupt".utf8)
        )

        let target = try makeRoots()
        defer { try? FileManager.default.removeItem(at: target.root) }
        let existing = target.roots.documents.appendingPathComponent("book.epub")
        try write("keep-me", to: existing)
        let targetEngine = FullBackupEngine(roots: target.roots)

        do {
            _ = try await targetEngine.stageRestore(connection: connection, summary: summary)
            Issue.record("restore should have rejected a corrupt object")
        } catch let error as FullBackupError {
            #expect(error == .checksumMismatch)
        }
        #expect(!FileManager.default.fileExists(
            atPath: FullBackupRestoreStore.pendingURL(roots: target.roots).path
        ))
        #expect(try String(contentsOf: existing, encoding: .utf8) == "keep-me")
    }

    @Test("a manifest path escaping its root is rejected")
    func pathTraversalIsRejected() throws {
        let temp = try makeRoots()
        defer { try? FileManager.default.removeItem(at: temp.root) }
        let manifest = FullBackupManifest(
            schemaVersion: FullBackupConstants.schemaVersion,
            snapshotId: UUID(),
            deviceId: "test-device",
            deviceName: "Test",
            appVersion: "3.0.9",
            appBuild: "23",
            createdAt: Date(),
            files: [FullBackupManifest.FileEntry(
                path: "documents/../../escape.txt",
                kind: .file,
                size: 1,
                sha256: String(repeating: "a", count: 64),
                modifiedAtMillis: nil
            )],
            totalBytes: 1
        )
        #expect(throws: FullBackupError.unsafePath) {
            try FullBackupEngine.validate(manifest: manifest, roots: temp.roots)
        }
        #expect(throws: FullBackupError.unsafePath) {
            _ = try FullBackupPathResolver.destination(
                for: "/absolute/path", roots: temp.roots
            )
        }
        #expect(try FullBackupPathResolver.destination(
            for: "support/books_meta.json", roots: temp.roots
        ) == temp.roots.applicationSupport.appendingPathComponent("books_meta.json").standardizedFileURL)
    }

    @Test("download categories follow the backup selection")
    func selectionControlsDownloadCategories() throws {
        let temp = try makeRoots()
        defer { try? FileManager.default.removeItem(at: temp.root) }
        try write("book", to: temp.roots.documents.appendingPathComponent("book.epub"))
        try write("font", to: temp.roots.documents.appendingPathComponent("fonts/font.ttf"))
        try write("chapter", to: temp.roots.applicationSupport.appendingPathComponent("online_cache/book/1.txt"))
        try write("page", to: temp.roots.applicationSupport.appendingPathComponent("manga/book/0/p.jpg"))
        try write("remote", to: temp.roots.caches.appendingPathComponent("RemoteLibrary/book/v1/book.epub"))
        try write("off-shelf", to: temp.roots.applicationSupport.appendingPathComponent("books_meta.reading.json"))
        try write("{}", to: temp.roots.applicationSupport.appendingPathComponent("calibre-wireless-device.json"))
        try write("pending", to: temp.roots.library.appendingPathComponent("CalibreProgress/pending.json"))

        let all = try FullBackupCatalog.collectFileItems(roots: temp.roots)
        let allPaths = Set(all.map(\.path))
        #expect(allPaths.contains("documents/book.epub"))
        #expect(allPaths.contains("documents/fonts/font.ttf"))
        #expect(allPaths.contains("support/online_cache/book/1.txt"))
        #expect(allPaths.contains("support/manga/book/0/p.jpg"))
        #expect(allPaths.contains("caches/RemoteLibrary/book/v1/book.epub"))

        let coreOnly = try FullBackupCatalog.collectFileItems(
            roots: temp.roots,
            selection: FullBackupSelection(includePersonalFiles: false, includeDownloads: false)
        )
        let corePaths = Set(coreOnly.map(\.path))
        #expect(corePaths == [
            "documents/fonts/font.ttf",
            "support/books_meta.reading.json",
            "support/calibre-wireless-device.json",
            "library/CalibreProgress/pending.json",
        ])

        let assetsAndDownloads = try FullBackupCatalog.collectFileItems(
            roots: temp.roots,
            selection: FullBackupSelection(includePersonalFiles: false, includeDownloads: true)
        )
        let assetDownloadPaths = Set(assetsAndDownloads.map(\.path))
        #expect(!assetDownloadPaths.contains("documents/book.epub"))
        #expect(assetDownloadPaths.contains("documents/fonts/font.ttf"))
        #expect(assetDownloadPaths.contains("support/online_cache/book/1.txt"))
        #expect(assetDownloadPaths.contains("caches/RemoteLibrary/book/v1/book.epub"))
    }

    @Test("a large file uploads in chunks, reuses unchanged chunks, and restores assembled")
    func chunkedIncrementalAndRestore() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let source = try makeRoots()
        defer { try? FileManager.default.removeItem(at: source.root) }
        let target = try makeRoots()
        defer { try? FileManager.default.removeItem(at: target.root) }

        let suite = "full-backup-chunked-\(UUID().uuidString)"
        let sourceDefaults = try #require(UserDefaults(suiteName: suite))
        defer { sourceDefaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: sourceDefaults, domainName: suite
        )
        let file = try write(
            "AAAABBBBCCCC",
            to: source.roots.applicationSupport.appendingPathComponent("online_cache/book/1.txt")
        )
        let chunking = FullBackupChunking(thresholdBytes: 4, chunkSizeBytes: 4)
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-chunks", deviceName: "Test iPhone",
            appVersion: "3.0.9", appBuild: "23"
        )
        let stateSuite = "full-backup-chunked-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let engine = FullBackupEngine(
            roots: source.roots, chunking: chunking,
            stateStore: FullBackupStateStore(defaults: stateDefaults)
        )
        let firstSummary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        let pointerData = try #require(server.file(atPath:
            "/yuedu/full/v2/devices/\(device.deviceId)/current.json"))
        let pointer = try FullBackupCoding.decoder.decode(FullBackupDevicePointer.self, from: pointerData)
        let manifestData = try #require(server.file(atPath:
            "/yuedu/full/v2/devices/\(device.deviceId)/snapshots/\(pointer.snapshotFile)"))
        let manifest = try FullBackupCoding.decoder.decode(FullBackupManifest.self, from: manifestData)
        let entry = try #require(manifest.files.first {
            $0.path == "support/online_cache/book/1.txt"
        })
        #expect(entry.chunks?.count == 3)
        #expect(entry.chunks?.reduce(Int64(0)) { $0 + $1.size } == 12)
        let firstPutCount = server.requestCount(method: "PUT")

        // Replacing the first chunk only: the other two chunks stay on the server.
        try write("XXXXBBBBCCCC", to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: file.path
        )
        let secondSummary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(secondSummary.snapshotId != firstSummary.snapshotId)
        #expect(server.requestCount(method: "PUT") == firstPutCount + 3)

        let targetEngine = FullBackupEngine(roots: target.roots, chunking: chunking)
        _ = try await targetEngine.stageRestore(connection: connection, summary: secondSummary)
        let targetSuite = "full-backup-chunked-target-\(UUID().uuidString)"
        let targetDefaults = try #require(UserDefaults(suiteName: targetSuite))
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }
        let applied = try FullBackupRestoreBootstrap.applyPendingRestore(
            roots: target.roots, defaults: targetDefaults, defaultsDomainName: targetSuite
        )
        #expect(applied)
        let restored = target.roots.applicationSupport
            .appendingPathComponent("online_cache/book/1.txt")
        #expect(try String(contentsOf: restored, encoding: .utf8) == "XXXXBBBBCCCC")
    }

    @Test("retention prunes old snapshots and garbage-collects unreferenced objects")
    func retentionAndGarbageCollection() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-retention-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(defaults: defaults, domainName: suite)
        let file = try write("one", to: roots.roots.documents.appendingPathComponent("book.txt"))
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-retention", deviceName: "Test iPhone",
            appVersion: "3.0.9", appBuild: "23"
        )
        let stateSuite = "full-backup-retention-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let engine = FullBackupEngine(
            roots: roots.roots, retentionCount: 1, garbageCollectionGrace: 0,
            stateStore: FullBackupStateStore(defaults: stateDefaults)
        )
        let orphanHash = FullBackupDigest.sha256Hex(Data("orphan".utf8))
        server.setFile(
            path: "/yuedu/full/v2/objects/\(orphanHash)",
            data: Data("orphan".utf8),
            modified: Date(timeIntervalSince1970: 0)
        )
        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(server.file(atPath: "/yuedu/full/v2/objects/\(orphanHash)") != nil,
                "cleanup waits until a subsequent backup")

        try write("two", to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: file.path
        )
        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        let snapshots = server.filePaths().filter {
            $0.contains("/devices/\(device.deviceId)/snapshots/snapshot-")
        }
        #expect(snapshots.count == 1)
        let oldHash = FullBackupDigest.sha256Hex(Data("one".utf8))
        let newHash = FullBackupDigest.sha256Hex(Data("two".utf8))
        #expect(server.file(atPath: "/yuedu/full/v2/objects/\(orphanHash)") == nil)
        #expect(server.file(atPath: "/yuedu/full/v2/objects/\(oldHash)") == nil)
        #expect(server.file(atPath: "/yuedu/full/v2/objects/\(newHash)") != nil)
    }

    @Test("concurrent uploads dedupe objects and stay within the upload limit")
    func concurrentUploadsDedupeAndRespectLimit() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-concurrent-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(defaults: defaults, domainName: suite)
        try write("same-content", to: roots.roots.documents.appendingPathComponent("a.txt"))
        try write("same-content", to: roots.roots.documents.appendingPathComponent("b.txt"))
        for index in 0..<4 {
            try write("content-\(index)", to: roots.roots.documents.appendingPathComponent("file-\(index).txt"))
        }
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-concurrent", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        server.setPutDelay(0.2)
        let engine = FullBackupEngine(roots: roots.roots, uploadConcurrency: 3)
        _ = try await engine.backup(connection: connection, device: device, defaultsData: defaultsData)

        #expect(server.maxConcurrentPuts() >= 2)
        #expect(server.maxConcurrentPuts() <= 3)
        let objectPuts = server.requestPaths(method: "PUT").filter { $0.contains("/objects/") }
        #expect(Set(objectPuts).count == objectPuts.count, "each content-addressed object is uploaded once")
        let sharedHash = FullBackupDigest.sha256Hex(Data("same-content".utf8))
        #expect(objectPuts.filter { $0.hasSuffix(sharedHash) }.count == 1)
    }

    @Test("a failed upload cancels siblings and publishes no snapshot or pointer")
    func failedUploadPublishesNothing() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-failed-upload-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(defaults: defaults, domainName: suite)
        var hashes: [String] = []
        for index in 0..<4 {
            let content = "upload-\(index)"
            try write(content, to: roots.roots.documents.appendingPathComponent("file-\(index).txt"))
            hashes.append(FullBackupDigest.sha256Hex(Data(content.utf8)))
        }
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-failed-upload", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        server.setPutDelay(0.15)
        for hash in hashes {
            server.setPutFailure(path: FullBackupEngine.objectPath(hash), status: 500)
        }
        let engine = FullBackupEngine(roots: roots.roots, uploadConcurrency: 3)
        do {
            _ = try await engine.backup(connection: connection, device: device, defaultsData: defaultsData)
            Issue.record("backup should fail when an object upload fails")
        } catch let error as FullBackupError {
            #expect(error == .server(500))
        }
        #expect(server.file(atPath:
            "/yuedu/full/v2/devices/\(device.deviceId)/current.json") == nil)
        #expect(!server.filePaths().contains { $0.contains("/snapshots/snapshot-") })
    }

    @Test("rate-limited object uploads retry and succeed")
    func rateLimitedUploadRetries() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-rate-limit-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(defaults: defaults, domainName: suite)
        try write("retry-me", to: roots.roots.documents.appendingPathComponent("retry.txt"))
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-rate-limit", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        let hash = FullBackupDigest.sha256Hex(Data("retry-me".utf8))
        let objectPath = FullBackupEngine.objectPath(hash)
        server.setPutFailureSequence(path: objectPath, statuses: [429, 503])
        let engine = FullBackupEngine(roots: roots.roots, uploadConcurrency: 1)
        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(server.file(atPath: objectPath) == Data("retry-me".utf8))
        #expect(server.requestPaths(method: "PUT").filter { $0 == objectPath }.count == 3)
    }

    @Test("ensuring an existing directory tree sends one MKCOL")
    func existingDirectoryNeedsOneMKCOL() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let client = try FullBackupWebDAVClient(connection: connection)
        try await client.ensureDirectories(FullBackupConstants.objectsDirectory)
        let firstCount = server.requestCount(method: "MKCOL")
        #expect(firstCount > 1)
        try await client.ensureDirectories(FullBackupConstants.objectsDirectory)
        #expect(server.requestCount(method: "MKCOL") == firstCount + 1)
    }

    @Test("a newer concurrent snapshot wins the pointer conflict and survives retention")
    func concurrentBackupKeepsNewerSnapshot() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-conflict-newer-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(defaults: defaults, domainName: suite)
        try write("local", to: roots.roots.documents.appendingPathComponent("book.txt"))
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-conflict", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        let fixture = try remoteSnapshotFixture(
            deviceId: device.deviceId, createdAt: Date(timeIntervalSinceNow: 3600)
        )
        server.setPutHook { path in
            guard path.contains("/objects/") else { return }
            server.setFile(path: fixture.snapshotPath, data: fixture.snapshotData)
            server.setFile(path: fixture.pointerPath, data: fixture.pointerData)
        }
        let engine = FullBackupEngine(roots: roots.roots, retentionCount: 1, garbageCollectionGrace: 0)
        let summary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(summary.snapshotId == fixture.snapshotId)
        let pointerData = try #require(server.file(atPath: fixture.pointerPath))
        let pointer = try FullBackupCoding.decoder.decode(FullBackupDevicePointer.self, from: pointerData)
        #expect(pointer.snapshotId == fixture.snapshotId)
        #expect(server.file(atPath: fixture.snapshotPath) != nil)
    }

    @Test("a newer local snapshot replaces an older concurrent snapshot")
    func concurrentBackupPublishesNewerSnapshot() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-conflict-older-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(defaults: defaults, domainName: suite)
        try write("local", to: roots.roots.documents.appendingPathComponent("book.txt"))
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-conflict-old", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        let fixture = try remoteSnapshotFixture(
            deviceId: device.deviceId, createdAt: Date(timeIntervalSince1970: 1_000)
        )
        server.setPutHook { path in
            guard path.contains("/objects/") else { return }
            server.setFile(path: fixture.snapshotPath, data: fixture.snapshotData)
            server.setFile(path: fixture.pointerPath, data: fixture.pointerData)
        }
        let engine = FullBackupEngine(roots: roots.roots)
        let summary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(summary.snapshotId != fixture.snapshotId)
        let pointerData = try #require(server.file(atPath: fixture.pointerPath))
        let pointer = try FullBackupCoding.decoder.decode(FullBackupDevicePointer.self, from: pointerData)
        #expect(pointer.snapshotId == summary.snapshotId)
    }

    @Test("backup secrets cipher encrypts with a passphrase and rejects the wrong one")
    func secretCipherRoundTrip() throws {
        let material = try FullBackupSecretCipher.makeKeyMaterial(
            passphrase: "correct horse", iterations: 1_000
        )
        let plaintext = Data("secret payload".utf8)
        let encrypted = try FullBackupSecretCipher.encrypt(plaintext, keyMaterial: material)
        #expect(try FullBackupSecretCipher.decrypt(encrypted, passphrase: "correct horse") == plaintext)
        #expect(FullBackupSecretCipher.matches(
            passphrase: "correct horse", salt: material.salt,
            iterations: material.iterations, verifier: material.verifier
        ))
        #expect(!FullBackupSecretCipher.matches(
            passphrase: "wrong", salt: material.salt,
            iterations: material.iterations, verifier: material.verifier
        ))
        do {
            _ = try FullBackupSecretCipher.decrypt(encrypted, passphrase: "wrong")
            Issue.record("wrong passphrase should not decrypt")
        } catch let error as FullBackupError {
            #expect(error == .wrongBackupPassphrase)
        }
    }

    @Test("encrypted secrets are reused when unchanged and restored with the passphrase")
    func encryptedSecretsRoundTrip() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let source = try makeRoots()
        defer { try? FileManager.default.removeItem(at: source.root) }
        let target = try makeRoots()
        defer { try? FileManager.default.removeItem(at: target.root) }

        let secretAccount = "full-backup-secret-\(UUID().uuidString)"
        let secretValue = "token-\(UUID().uuidString)"
        #expect(KeychainHelper.save(
            account: secretAccount, data: secretValue, service: KeychainHelper.aiService
        ))
        defer { KeychainHelper.delete(account: secretAccount, service: KeychainHelper.aiService) }
        let cookieText = "{\"example.com\":\"session=abc\"}"
        try write(cookieText, to: source.roots.library.appendingPathComponent("legado_cookies.json"))

        let suite = "full-backup-secrets-\(UUID().uuidString)"
        let sourceDefaults = try #require(UserDefaults(suiteName: suite))
        defer { sourceDefaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: sourceDefaults, domainName: suite
        )
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-secrets", deviceName: "Test iPhone",
            appVersion: "3.0.9", appBuild: "23"
        )
        let engine = FullBackupEngine(roots: source.roots, secretsIterations: 1_000)
        let summary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData,
            secretsPassphrase: "passphrase-123"
        )
        let pointerData = try #require(server.file(atPath:
            "/yuedu/full/v2/devices/\(device.deviceId)/current.json"))
        let pointer = try FullBackupCoding.decoder.decode(FullBackupDevicePointer.self, from: pointerData)
        let manifestData = try #require(server.file(atPath:
            "/yuedu/full/v2/devices/\(device.deviceId)/snapshots/\(pointer.snapshotFile)"))
        let manifest = try FullBackupCoding.decoder.decode(FullBackupManifest.self, from: manifestData)
        let secretsEntry = try #require(manifest.files.first(where: { $0.isGeneratedSecrets }))
        #expect(manifest.secretsDigest != nil)
        #expect(manifest.secretsKeyVerifier != nil)
        let encrypted = try #require(server.file(atPath:
            "/yuedu/full/v2/objects/\(secretsEntry.sha256)"))
        #expect(!String(data: encrypted, encoding: .utf8)!.contains(secretValue))

        let firstPutCount = server.requestCount(method: "PUT")
        let unchanged = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData,
            secretsPassphrase: "passphrase-123"
        )
        #expect(unchanged.snapshotId == summary.snapshotId)
        #expect(server.requestCount(method: "PUT") == firstPutCount)

        let targetEngine = FullBackupEngine(roots: target.roots, secretsIterations: 1_000)
        do {
            _ = try await targetEngine.stageRestore(
                connection: connection, summary: summary, secretsPassphrase: "wrong-passphrase"
            )
            Issue.record("wrong passphrase should stop the restore")
        } catch let error as FullBackupError {
            #expect(error == .wrongBackupPassphrase)
        }
        #expect(!FileManager.default.fileExists(
            atPath: FullBackupRestoreStore.pendingURL(roots: target.roots).path
        ))
        _ = try await targetEngine.stageRestore(
            connection: connection, summary: summary, secretsPassphrase: "passphrase-123"
        )
        let targetSuite = "full-backup-secrets-target-\(UUID().uuidString)"
        let targetDefaults = try #require(UserDefaults(suiteName: targetSuite))
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }
        let applied = try FullBackupRestoreBootstrap.applyPendingRestore(
            roots: target.roots, defaults: targetDefaults, defaultsDomainName: targetSuite,
            secretsPassphrase: "passphrase-123"
        )
        #expect(applied)
        #expect(KeychainHelper.load(
            account: secretAccount, service: KeychainHelper.aiService
        ) == secretValue)
        #expect(try String(
            contentsOf: target.roots.library.appendingPathComponent("legado_cookies.json"),
            encoding: .utf8
        ) == cookieText)
    }

    @Test("WebDAV password migrates from legacy defaults to Keychain")
    func webDAVCredentialsMigration() throws {
        let suite = "full-backup-credentials-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            WebDAVCredentials.savePassword("", defaults: defaults)
        }
        WebDAVCredentials.savePassword("", defaults: defaults)
        defaults.set("legacy-password", forKey: WebDAVCredentials.legacyDefaultsKey)

        #expect(WebDAVCredentials.loadPassword(defaults: defaults) == "legacy-password")
        #expect(defaults.string(forKey: WebDAVCredentials.legacyDefaultsKey) == nil)
        #expect(WebDAVCredentials.loadPassword(defaults: defaults) == "legacy-password")

        WebDAVCredentials.savePassword("new-password", defaults: defaults)
        #expect(WebDAVCredentials.loadPassword(defaults: defaults) == "new-password")
        #expect(defaults.string(forKey: WebDAVCredentials.legacyDefaultsKey) == nil)
        WebDAVCredentials.savePassword("", defaults: defaults)
        #expect(WebDAVCredentials.loadPassword(defaults: defaults) == "")
    }

    @Test("first backup creates directories top-down and publishes the pointer without read-back")
    func firstBackupConditionalPointer() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-pointer-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: defaults, domainName: suite
        )
        let stateSuite = "full-backup-pointer-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let file = try write("one", to: roots.roots.documents.appendingPathComponent("book.txt"))
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-pointer", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        let engine = FullBackupEngine(
            roots: roots.roots, stateStore: FullBackupStateStore(defaults: stateDefaults)
        )

        let first = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(server.requestCount(method: "MKCOL") == 7)
        #expect(server.requestPaths(method: "GET").allSatisfy { !$0.hasSuffix("/current.json") },
                "a new pointer is created with If-None-Match: * and needs no read-back")
        #expect(server.requestPaths(method: "PUT").filter { $0.hasSuffix("/current.json") }.count == 1)

        FullBackupStateStore(defaults: stateDefaults).recordGarbageCollection(at: Date())
        try write("two-two", to: file)
        let second = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(second.snapshotId != first.snapshotId)
        #expect(server.requestPaths(method: "GET").filter { $0.hasSuffix("/current.json") }.count == 1,
                "an existing pointer is read once to resolve the base, then updated with If-Match")
        #expect(server.requestPaths(method: "PUT").filter { $0.hasSuffix("/current.json") }.count == 2)
    }

    @Test("a conditional pointer update keeps a newer snapshot written after the base was read")
    func conditionalPointerUpdateConflictKeepsNewer() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-pointer-conflict-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: defaults, domainName: suite
        )
        let stateSuite = "full-backup-pointer-conflict-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let file = try write("base", to: roots.roots.documents.appendingPathComponent("book.txt"))
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-pointer-conflict", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        let engine = FullBackupEngine(
            roots: roots.roots, stateStore: FullBackupStateStore(defaults: stateDefaults)
        )
        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )

        let fixture = try remoteSnapshotFixture(
            deviceId: device.deviceId, createdAt: Date(timeIntervalSinceNow: 3600)
        )
        server.setPutHook { path in
            guard path.contains("/objects/") else { return }
            server.setFile(path: fixture.snapshotPath, data: fixture.snapshotData)
            server.setFile(path: fixture.pointerPath, data: fixture.pointerData)
        }
        try write("changed-changed", to: file)
        let summary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(summary.snapshotId == fixture.snapshotId)
        let pointerData = try #require(server.file(atPath: fixture.pointerPath))
        let pointer = try FullBackupCoding.decoder.decode(
            FullBackupDevicePointer.self, from: pointerData
        )
        #expect(pointer.snapshotId == fixture.snapshotId)
    }

    @Test("pointer publish falls back to read-back verification without file ETags")
    func pointerPublishFallbackWithoutETags() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-etag-fallback-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: defaults, domainName: suite
        )
        let stateSuite = "full-backup-etag-fallback-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let file = try write("one", to: roots.roots.documents.appendingPathComponent("book.txt"))
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-etag-fallback", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        let engine = FullBackupEngine(
            roots: roots.roots, stateStore: FullBackupStateStore(defaults: stateDefaults)
        )
        let first = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        FullBackupStateStore(defaults: stateDefaults).recordGarbageCollection(at: Date())
        server.setEntityTagUnsupported(true)
        try write("two-two", to: file)
        let second = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(second.snapshotId != first.snapshotId)
        let pointerData = try #require(server.file(atPath:
            "/yuedu/full/v2/devices/\(device.deviceId)/current.json"))
        let pointer = try FullBackupCoding.decoder.decode(
            FullBackupDevicePointer.self, from: pointerData
        )
        #expect(pointer.snapshotId == second.snapshotId)
        let pointerGets = server.requestPaths(method: "GET").filter {
            $0.hasSuffix("/current.json")
        }.count
        #expect(pointerGets == 3, "fallback reads the pointer before and after the update")
    }

    @Test("restore downloads objects concurrently within the download limit")
    func restoreDownloadsConcurrently() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let source = try makeRoots()
        defer { try? FileManager.default.removeItem(at: source.root) }
        let target = try makeRoots()
        defer { try? FileManager.default.removeItem(at: target.root) }
        let suite = "full-backup-download-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: defaults, domainName: suite
        )
        for index in 0..<4 {
            try write(
                "content-\(index)",
                to: source.roots.documents.appendingPathComponent("file-\(index).txt")
            )
        }
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-download", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        let stateSuite = "full-backup-download-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let engine = FullBackupEngine(
            roots: source.roots, stateStore: FullBackupStateStore(defaults: stateDefaults)
        )
        let summary = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )

        let targetEngine = FullBackupEngine(roots: target.roots, downloadConcurrency: 3)
        server.setGetDelay(0.15)
        _ = try await targetEngine.stageRestore(connection: connection, summary: summary)
        #expect(server.maxConcurrentGets() >= 2)
        #expect(server.maxConcurrentGets() <= 3)
        #expect(FileManager.default.fileExists(
            atPath: FullBackupRestoreStore.pendingURL(roots: target.roots).path
        ))
    }

    @Test("snapshot pruning runs every backup while garbage collection waits for its interval")
    func cleanupCadenceSkipsRecentGarbageCollection() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-gc-cadence-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: defaults, domainName: suite
        )
        let stateSuite = "full-backup-gc-cadence-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let file = try write("one", to: roots.roots.documents.appendingPathComponent("book.txt"))
        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-cadence", deviceName: "Test iPhone",
            appVersion: "3.1.0", appBuild: "24"
        )
        let engine = FullBackupEngine(
            roots: roots.roots, retentionCount: 1, garbageCollectionGrace: 0,
            garbageCollectionInterval: 3_600,
            stateStore: FullBackupStateStore(defaults: stateDefaults)
        )
        let oneHash = FullBackupDigest.sha256Hex(Data("one".utf8))
        let twoHash = FullBackupDigest.sha256Hex(Data("two-two".utf8))
        let threeHash = FullBackupDigest.sha256Hex(Data("three-three-three".utf8))
        let fourHash = FullBackupDigest.sha256Hex(Data("four-four-four-four".utf8))

        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        try write("two-two", to: file)
        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(server.file(atPath: FullBackupEngine.objectPath(oneHash)) == nil)
        #expect(server.file(atPath: FullBackupEngine.objectPath(twoHash)) != nil)

        try write("three-three-three", to: file)
        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        let snapshotPaths = server.filePaths().filter {
            $0.contains("/devices/\(device.deviceId)/snapshots/snapshot-")
        }
        #expect(snapshotPaths.count == 1, "manifest retention still runs on every backup")
        #expect(server.file(atPath: FullBackupEngine.objectPath(twoHash)) != nil,
                "unreferenced objects wait for the next garbage-collection window")
        #expect(server.file(atPath: FullBackupEngine.objectPath(threeHash)) != nil)

        FullBackupStateStore(defaults: stateDefaults).recordGarbageCollection(
            at: Date(timeIntervalSinceNow: -7_200)
        )
        try write("four-four-four-four", to: file)
        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )
        #expect(server.file(atPath: FullBackupEngine.objectPath(twoHash)) == nil)
        #expect(server.file(atPath: FullBackupEngine.objectPath(threeHash)) == nil)
        #expect(server.file(atPath: FullBackupEngine.objectPath(fourHash)) != nil)
    }

    @Test("backup flushes a debounced shelf save before collecting the shelf file")
    @MainActor
    func flushesPendingShelfSave() async throws {
        let server = try await FullBackupLoopbackServer()
        defer { server.stop() }
        let roots = try makeRoots()
        defer { try? FileManager.default.removeItem(at: roots.root) }
        let suite = "full-backup-pending-save-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultsData = try FullBackupCatalog.captureDefaultsData(
            defaults: defaults, domainName: suite
        )
        let stateSuite = "full-backup-pending-save-state-\(UUID().uuidString)"
        let stateDefaults = try #require(UserDefaults(suiteName: stateSuite))
        defer { stateDefaults.removePersistentDomain(forName: stateSuite) }
        let shelfURL = roots.roots.applicationSupport.appendingPathComponent("books_meta.json")
        let store = BookStore(metadataFileURL: shelfURL)
        FullBackupLocalWrites.bind(bookStore: store)
        defer {
            store.cancelPendingMetadataSave()
            FullBackupLocalWrites.bind(bookStore: nil)
        }
        let book = ReadingBook(
            title: "未落盤的書", author: "作者", source: "local", contentFilename: "missing.epub"
        )
        store.replaceRecords([book])
        store.saveMeta()
        #expect(store.hasPendingMetadataSave)
        #expect(!FileManager.default.fileExists(atPath: shelfURL.path))

        let connection = FullBackupConnection(
            serverUrl: "http://127.0.0.1:\(server.port)", username: "reader", password: "secret"
        )
        let device = FullBackupDeviceInfo(
            deviceId: "test-device-pending-save", deviceName: "Test iPhone",
            appVersion: "3.2.2", appBuild: "27"
        )
        let engine = FullBackupEngine(
            roots: roots.roots, stateStore: FullBackupStateStore(defaults: stateDefaults)
        )
        _ = try await engine.backup(
            connection: connection, device: device, defaultsData: defaultsData
        )

        let shelf = try JSONDecoder().decode([ReadingBook].self, from: Data(contentsOf: shelfURL))
        #expect(shelf.map(\.title) == [book.title])
        let pointerData = try #require(server.file(atPath:
            "/yuedu/full/v2/devices/\(device.deviceId)/current.json"))
        let pointer = try FullBackupCoding.decoder.decode(
            FullBackupDevicePointer.self, from: pointerData
        )
        let manifestData = try #require(server.file(atPath:
            "/yuedu/full/v2/devices/\(device.deviceId)/snapshots/\(pointer.snapshotFile)"))
        let manifest = try FullBackupCoding.decoder.decode(
            FullBackupManifest.self, from: manifestData
        )
        let entry = try #require(manifest.files.first { $0.path == "support/books_meta.json" })
        let object = try #require(server.file(atPath:
            "/yuedu/full/v2/objects/\(entry.sha256)"))
        let backedUp = try JSONDecoder().decode([ReadingBook].self, from: object)
        #expect(backedUp.map(\.title) == [book.title])
    }

    // MARK: - Fixtures

    private func remoteSnapshotFixture(
        deviceId: String,
        createdAt: Date
    ) throws -> (snapshotId: UUID, snapshotPath: String, snapshotData: Data,
                 pointerPath: String, pointerData: Data) {
        let snapshotId = UUID()
        let snapshotFile = FullBackupEngine.snapshotFileName(snapshotId)
        let manifest = FullBackupManifest(
            schemaVersion: FullBackupConstants.schemaVersion,
            snapshotId: snapshotId,
            deviceId: deviceId,
            deviceName: "Concurrent iPhone",
            appVersion: "3.1.0",
            appBuild: "24",
            createdAt: createdAt,
            files: [],
            totalBytes: 0
        )
        let pointer = FullBackupDevicePointer(
            schemaVersion: FullBackupConstants.schemaVersion,
            snapshotId: snapshotId,
            snapshotFile: snapshotFile
        )
        let devicePath = try FullBackupEngine.deviceDirectory(deviceId)
        return (
            snapshotId,
            devicePath + "/snapshots/" + snapshotFile,
            try FullBackupCoding.encoder.encode(manifest),
            devicePath + "/current.json",
            try FullBackupCoding.encoder.encode(pointer)
        )
    }

    private func makeRoots() throws -> (root: URL, roots: FullBackupLocationRoots) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("full-backup-test-\(UUID().uuidString)", isDirectory: true)
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let support = root.appendingPathComponent("Application Support", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        for dir in [documents, support, library, caches] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return (root, FullBackupLocationRoots(
            documents: documents, applicationSupport: support, library: library, caches: caches
        ))
    }

    @discardableResult
    private func write(_ string: String, to url: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(string.utf8).write(to: url, options: .atomic)
        return url
    }
}

// MARK: - Minimal WebDAV server

private final class FullBackupLoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "full-backup-loopback")
    private let state = FullBackupServerState()
    let port: UInt16

    init() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let queue = self.queue
        let state = self.state
        listener.newConnectionHandler = { connection in
            let session = FullBackupServerConnection(
                connection: connection, queue: queue, state: state
            )
            session.start()
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let ready = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard ready.withLock({ let first = !$0; $0 = true; return first }) else { return }
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    guard ready.withLock({ let first = !$0; $0 = true; return first }) else { return }
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    func requestCount(method: String) -> Int {
        state.requestCount(method: method)
    }

    func setFile(path: String, data: Data, modified: Date = Date()) {
        state.setFile(path: path, data: data, modified: modified)
    }

    func setPutDelay(_ delay: TimeInterval) {
        state.setPutDelay(delay)
    }

    func setGetDelay(_ delay: TimeInterval) {
        state.setGetDelay(delay)
    }

    func setEntityTagUnsupported(_ unsupported: Bool) {
        state.setEntityTagUnsupported(unsupported)
    }

    func setPutFailure(path: String, status: Int) {
        state.setPutFailure(path: path, status: status)
    }

    func setPutFailureSequence(path: String, statuses: [Int]) {
        state.setPutFailureSequence(path: path, statuses: statuses)
    }

    func setPutHook(_ hook: (@Sendable (String) -> Void)?) {
        state.setPutHook(hook)
    }

    func maxConcurrentPuts() -> Int {
        state.maxConcurrentPuts()
    }

    func maxConcurrentGets() -> Int {
        state.maxConcurrentGets()
    }

    func requestPaths(method: String) -> [String] {
        state.requestPaths(method: method)
    }

    func file(atPath path: String) -> Data? {
        state.get(path)
    }

    func filePaths() -> [String] {
        state.filePaths()
    }
}

private final class FullBackupServerState: @unchecked Sendable {
    struct RequestRecord {
        let method: String
        let path: String
    }

    private struct StoredFile {
        var data: Data
        var modified: Date
        var etag: String
    }

    enum PropfindResult {
        case multistatus(String)
        case notFound
        case methodNotAllowed
    }

    private let lock = NSLock()
    private var directories: Set<String> = ["/"]
    private var files: [String: StoredFile] = [:]
    private var requests: [RequestRecord] = []
    private var nextRevision = 0
    private var activePuts = 0
    private var peakActivePuts = 0
    private var putDelay: TimeInterval = 0
    private var activeGets = 0
    private var peakActiveGets = 0
    private var getDelay: TimeInterval = 0
    private var entityTagUnsupported = false
    private var putFailures: [String: Int] = [:]
    private var putFailureSequences: [String: [Int]] = [:]
    private var putHook: (@Sendable (String) -> Void)?

    static func normalized(_ path: String) -> String {
        var value = path
        if let query = value.firstIndex(of: "?") { value = String(value[..<query]) }
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value.isEmpty ? "/" : value
    }

    private static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "/" }
        if slash == path.startIndex { return "/" }
        return String(path[..<slash])
    }

    func record(method: String, path: String) {
        lock.lock()
        requests.append(RequestRecord(method: method, path: Self.normalized(path)))
        lock.unlock()
    }

    func requestCount(method: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0.method == method }.count
    }

    func requestPaths(method: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0.method == method }.map(\.path)
    }

    func setPutDelay(_ delay: TimeInterval) {
        lock.lock(); putDelay = max(0, delay); lock.unlock()
    }

    var currentPutDelay: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return putDelay
    }

    func setGetDelay(_ delay: TimeInterval) {
        lock.lock(); getDelay = max(0, delay); lock.unlock()
    }

    var currentGetDelay: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return getDelay
    }

    func setEntityTagUnsupported(_ unsupported: Bool) {
        lock.lock(); entityTagUnsupported = unsupported; lock.unlock()
    }

    func beginGet() {
        lock.lock()
        activeGets += 1
        peakActiveGets = max(peakActiveGets, activeGets)
        lock.unlock()
    }

    func endGet() {
        lock.lock()
        activeGets = max(0, activeGets - 1)
        lock.unlock()
    }

    func maxConcurrentGets() -> Int {
        lock.lock(); defer { lock.unlock() }
        return peakActiveGets
    }

    func setPutFailure(path: String, status: Int) {
        lock.lock(); putFailures[Self.normalized(path)] = status; lock.unlock()
    }

    func setPutFailureSequence(path: String, statuses: [Int]) {
        lock.lock(); putFailureSequences[Self.normalized(path)] = statuses; lock.unlock()
    }

    func setPutHook(_ hook: (@Sendable (String) -> Void)?) {
        lock.lock(); putHook = hook; lock.unlock()
    }

    func firePutHook(_ path: String) {
        lock.lock()
        let hook = putHook
        putHook = nil
        lock.unlock()
        hook?(path)
    }

    func beginPut() {
        lock.lock()
        activePuts += 1
        peakActivePuts = max(peakActivePuts, activePuts)
        lock.unlock()
    }

    func endPut() {
        lock.lock()
        activePuts = max(0, activePuts - 1)
        lock.unlock()
    }

    func maxConcurrentPuts() -> Int {
        lock.lock(); defer { lock.unlock() }
        return peakActivePuts
    }

    func mkcol(_ path: String) -> Int {
        let normalized = Self.normalized(path)
        lock.lock(); defer { lock.unlock() }
        if directories.contains(normalized) { return 405 }
        guard directories.contains(Self.parent(of: normalized)) else { return 409 }
        directories.insert(normalized)
        return 201
    }

    private func makeETagLocked(data: Data) -> String {
        nextRevision += 1
        return "\"\(nextRevision)-\(data.count)\""
    }

    func put(
        _ path: String,
        data: Data,
        ifMatch: String?,
        ifNoneMatch: String?
    ) -> Int {
        let normalized = Self.normalized(path)
        lock.lock(); defer { lock.unlock() }
        if var sequence = putFailureSequences[normalized], !sequence.isEmpty {
            let status = sequence.removeFirst()
            putFailureSequences[normalized] = sequence
            return status
        }
        if let failure = putFailures[normalized] { return failure }
        guard directories.contains(Self.parent(of: normalized)) else { return 409 }
        let existing = files[normalized]
        if let ifMatch, existing?.etag != ifMatch { return 412 }
        if let ifNoneMatch {
            if ifNoneMatch == "*" {
                guard existing == nil else { return 412 }
            } else if existing?.etag == ifNoneMatch {
                return 412
            }
        }
        files[normalized] = StoredFile(
            data: data, modified: Date(), etag: makeETagLocked(data: data)
        )
        return 201
    }

    func setFile(path: String, data: Data, modified: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        files[Self.normalized(path)] = StoredFile(
            data: data, modified: modified, etag: makeETagLocked(data: data)
        )
    }

    func get(_ path: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return files[Self.normalized(path)]?.data
    }

    func delete(_ path: String) -> Int {
        let normalized = Self.normalized(path)
        lock.lock(); defer { lock.unlock() }
        guard files.removeValue(forKey: normalized) != nil else { return 404 }
        return 200
    }

    func filePaths() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(files.keys)
    }

    func propfind(_ path: String, depth: String) -> PropfindResult {
        let normalized = Self.normalized(path)
        lock.lock(); defer { lock.unlock() }
        if let stored = files[normalized] {
            guard depth == "0", !entityTagUnsupported else { return .methodNotAllowed }
            let name = URL(fileURLWithPath: normalized).lastPathComponent
            let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <d:multistatus xmlns:d="DAV:">
                \(Self.response(
                    href: normalized, displayName: name, isDirectory: false,
                    size: stored.data.count, modified: stored.modified, etag: stored.etag
                ))
            </d:multistatus>
            """
            return .multistatus(xml)
        }
        guard directories.contains(normalized) else { return .notFound }
        let childDirectories = directories.filter { Self.parent(of: $0) == normalized && $0 != normalized }
            .map { URL(fileURLWithPath: $0).lastPathComponent }
            .sorted()
        let childFiles = files.filter { Self.parent(of: $0.key) == normalized }
            .sorted { $0.key < $1.key }

        var xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
        """
        let collectionHref = normalized == "/" ? "/" : normalized + "/"
        xml += Self.response(href: collectionHref, displayName: nil, isDirectory: true, size: 0)
        if depth != "0" {
            for name in childDirectories {
                let childPath = normalized == "/" ? "/" + name : normalized + "/" + name
                xml += "    " + Self.response(href: childPath + "/", displayName: name, isDirectory: true, size: 0) + "\n"
            }
            for (path, stored) in childFiles {
                let name = URL(fileURLWithPath: path).lastPathComponent
                xml += "    " + Self.response(
                    href: path, displayName: name, isDirectory: false,
                    size: stored.data.count, modified: stored.modified
                ) + "\n"
            }
        }
        xml += "</d:multistatus>"
        return .multistatus(xml)
    }

    private static func response(
        href: String,
        displayName: String?,
        isDirectory: Bool,
        size: Int,
        modified: Date? = nil,
        etag: String? = nil
    ) -> String {
        let display = displayName.map { "<d:displayname>\(escape($0))</d:displayname>" } ?? ""
        let type = isDirectory ? "<d:resourcetype><d:collection/></d:resourcetype>" : "<d:resourcetype/>"
        let length = isDirectory ? "" : "<d:getcontentlength>\(size)</d:getcontentlength>"
        let etagText = etag.map { "<d:getetag>\(escape($0))</d:getetag>" } ?? ""
        let modifiedText: String
        if let modified {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            modifiedText = "<d:getlastmodified>\(formatter.string(from: modified))</d:getlastmodified>"
        } else {
            modifiedText = ""
        }
        return """
        <d:response>
          <d:href>\(escape(href))</d:href>
          <d:propstat><d:prop>\(display)\(type)\(length)\(etagText)\(modifiedText)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
        </d:response>
        """
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private final class FullBackupServerConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let state: FullBackupServerState
    private var buffer = Data()
    private var headersParsed = false
    private var headerEnd = 0
    private var bodyStart = 0
    private var expectedBody = 0
    private var method = ""
    private var path = ""
    private var depth = ""
    private var ifMatch: String?
    private var ifNoneMatch: String?
    private var sentContinue = false

    init(connection: NWConnection, queue: DispatchQueue, state: FullBackupServerState) {
        self.connection = connection
        self.queue = queue
        self.state = state
    }

    func start() {
        connection.start(queue: queue)
        readMore()
    }

    private func readMore() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty { buffer.append(data) }
            if processAvailable() { return }
            if isComplete || error != nil {
                connection.cancel()
            } else {
                readMore()
            }
        }
    }

    /// Returns true once a complete request was answered.
    private func processAvailable() -> Bool {
        if !headersParsed {
            let delimiter = Data("\r\n\r\n".utf8)
            guard let range = buffer.range(of: delimiter) else {
                if buffer.count > 1_048_576 { connection.cancel(); return true }
                return false
            }
            let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { connection.cancel(); return true }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { connection.cancel(); return true }
            method = String(parts[0]).uppercased()
            path = String(parts[1])
            var contentLength = 0
            var expectsContinue = false
            for line in lines.dropFirst() {
                let pieces = line.split(separator: ":", maxSplits: 1).map(String.init)
                guard pieces.count == 2 else { continue }
                let name = pieces[0].trimmingCharacters(in: .whitespaces).lowercased()
                let value = pieces[1].trimmingCharacters(in: .whitespaces)
                if name == "content-length" { contentLength = Int(value) ?? 0 }
                if name == "expect", value.lowercased().contains("100-continue") { expectsContinue = true }
                if name == "depth" { depth = value }
                if name == "if-match" { ifMatch = value }
                if name == "if-none-match" { ifNoneMatch = value }
            }
            headersParsed = true
            headerEnd = range.upperBound
            bodyStart = headerEnd
            expectedBody = max(0, contentLength)
            if expectsContinue && !sentContinue {
                sentContinue = true
                let interim = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
                connection.send(content: interim, completion: .contentProcessed { _ in })
            }
        }
        guard expectedBody == 0 || buffer.count >= headerEnd + expectedBody else { return false }
        let body = expectedBody == 0
            ? Data()
            : buffer.subdata(in: headerEnd..<(headerEnd + expectedBody))
        handle(body: body)
        return true
    }

    private func handle(body: Data) {
        state.record(method: method, path: path)
        switch method {
        case "MKCOL":
            let status = state.mkcol(path)
            send(status: status, body: Data())
        case "PUT":
            state.firePutHook(path)
            state.beginPut()
            let finish = { [self] in
                let status = state.put(
                    path, data: body, ifMatch: ifMatch, ifNoneMatch: ifNoneMatch
                )
                state.endPut()
                send(status: status, body: Data())
            }
            let delay = state.currentPutDelay
            if delay > 0 {
                queue.asyncAfter(deadline: .now() + delay, execute: finish)
            } else {
                finish()
            }
        case "PROPFIND":
            switch state.propfind(path, depth: depth) {
            case .multistatus(let xml):
                send(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"],
                     body: Data(xml.utf8))
            case .notFound:
                send(status: 404, body: Data())
            case .methodNotAllowed:
                send(status: 405, body: Data())
            }
        case "GET":
            state.beginGet()
            let finish = { [self] in
                let data = state.get(path)
                state.endGet()
                if let data {
                    send(status: 200, headers: ["Content-Type": "application/octet-stream"], body: data)
                } else {
                    send(status: 404, body: Data())
                }
            }
            let delay = state.currentGetDelay
            if delay > 0 {
                queue.asyncAfter(deadline: .now() + delay, execute: finish)
            } else {
                finish()
            }
        case "DELETE":
            let status = state.delete(path)
            send(status: status, body: Data())
        case "HEAD":
            if let data = state.get(path) {
                send(status: 200, headers: ["Content-Type": "application/octet-stream", "Content-Length": "\(data.count)"], body: Data(), includeLength: false)
            } else {
                send(status: 404, body: Data())
            }
        default:
            send(status: 405, body: Data())
        }
    }

    private func send(
        status: Int,
        headers: [String: String] = [:],
        body: Data,
        includeLength: Bool = true
    ) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 201: reason = "Created"
        case 207: reason = "Multi-Status"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 409: reason = "Conflict"
        case 412: reason = "Precondition Failed"
        default: reason = "Status"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        if includeLength { head += "Content-Length: \(body.count)\r\n" }
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "Connection: close\r\n\r\n"
        var response = Data(head.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }
}
