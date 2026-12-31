import CryptoKit
import Foundation

/// Where a restore waiting for the next cold launch lives. The directory is outside
/// every catalog path, so a pending restore is never included in another snapshot.
enum FullBackupRestoreStore {
    static let directoryName = "FullBackupRestore"
    static let pendingFileName = "pending.json"

    /// One stable staging directory: an interrupted download resumes from the objects
    /// already verified there instead of starting over with a new UUID directory.
    static let resumableStagingId = UUID(uuidString: "F0110B00-0000-4000-8000-000000000001")!

    static func directory(roots: FullBackupLocationRoots) -> URL {
        roots.applicationSupport.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func pendingURL(roots: FullBackupLocationRoots) -> URL {
        directory(roots: roots).appendingPathComponent(pendingFileName, isDirectory: false)
    }

    static func stagingDirectory(roots: FullBackupLocationRoots, id: UUID) -> URL {
        directory(roots: roots).appendingPathComponent("staging-\(id.uuidString)", isDirectory: true)
    }

    static func objectURL(in stagingDirectory: URL, sha256: String) -> URL {
        stagingDirectory
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(sha256, isDirectory: false)
    }

    /// A chunked file reassembled from its chunks during staging, keyed by the
    /// whole-file digest. The bootstrap installs this file instead of one object.
    static func assembledURL(in stagingDirectory: URL, sha256: String) -> URL {
        stagingDirectory
            .appendingPathComponent("assembled", isDirectory: true)
            .appendingPathComponent(sha256, isDirectory: false)
    }
}

/// The full-device backup transport and snapshot logic.
///
/// The engine runs off the main actor. It reads files into objects (streamed from
/// disk), writes the immutable objects before the snapshot manifest, and only then
/// publishes the device's `current.json` pointer. Files above the chunking threshold
/// are stored as fixed-size chunk objects, so an interrupted backup resumes from the
/// chunks already on the server. A restore downloads and verifies every object into a
/// resumable staging area and leaves a pending marker for the next cold launch;
/// `FullBackupRestoreBootstrap` swaps the files in before any store reads them.
actor FullBackupEngine {
    private let roots: FullBackupLocationRoots
    private let chunking: FullBackupChunking
    private let retentionCount: Int
    private let garbageCollectionGrace: TimeInterval
    private let garbageCollectionInterval: TimeInterval
    private let secretsIterations: Int
    private let uploadConcurrency: Int
    private let downloadConcurrency: Int
    private let metadataConcurrency: Int
    private let stateStore: FullBackupStateStore
    private let waitForLocalWrites: @Sendable () async throws -> Void
    private var cachedClient: (connection: FullBackupConnection, client: FullBackupWebDAVClient)?

    private enum UploadSource: Sendable {
        case data(Data)
        case file(URL)
        case chunk(URL, offset: Int64, size: Int64, sha256: String)
    }

    private struct UploadItem: Sendable {
        let sha256: String
        let path: String
        let source: UploadSource
    }

    private struct PointerState {
        let manifest: FullBackupManifest?
        let precondition: FullBackupWritePrecondition
        let conditional: Bool
    }

    private struct DownloadTask: Sendable {
        let index: Int
        let sha256: String
        let size: Int64
        let destination: URL
    }

    private struct DeviceScan: Sendable {
        let deviceId: String
        let snapshotsPath: String
        let pointerFile: String?
        let manifestFiles: [String]
    }

    private enum ManifestScanResult: Sendable {
        case scanned(path: String, referenced: Set<String>)
        case unreadable
        case missing
    }

    private struct ManifestRecord: Sendable {
        let file: String
        let createdAt: Date
    }

    private struct ManifestTask: Sendable {
        let snapshotsPath: String
        let file: String
        let path: String
    }

    init(
        roots: FullBackupLocationRoots = .live,
        chunking: FullBackupChunking = .standard,
        retentionCount: Int = 3,
        garbageCollectionGrace: TimeInterval = 24 * 60 * 60,
        garbageCollectionInterval: TimeInterval = 24 * 60 * 60,
        secretsIterations: Int = FullBackupSecretCipher.defaultIterations,
        uploadConcurrency: Int = 4,
        downloadConcurrency: Int = 4,
        metadataConcurrency: Int = 4,
        stateStore: FullBackupStateStore = FullBackupStateStore(),
        waitForLocalWrites: @escaping @Sendable () async throws -> Void = {
            try await FullBackupLocalWrites.waitUntilLanded()
        }
    ) {
        self.roots = roots
        self.chunking = chunking
        self.retentionCount = max(1, retentionCount)
        self.garbageCollectionGrace = max(0, garbageCollectionGrace)
        self.garbageCollectionInterval = max(0, garbageCollectionInterval)
        self.secretsIterations = max(1, secretsIterations)
        self.uploadConcurrency = max(1, uploadConcurrency)
        self.downloadConcurrency = max(1, downloadConcurrency)
        self.metadataConcurrency = max(1, metadataConcurrency)
        self.stateStore = stateStore
        self.waitForLocalWrites = waitForLocalWrites
    }

    /// Reuses the URLSession/connection pool across backups and snapshot/restore calls made
    /// for the same WebDAV connection; a changed server or account builds a new client.
    private func clientFor(_ connection: FullBackupConnection) throws -> FullBackupWebDAVClient {
        if let cachedClient, cachedClient.connection == connection {
            return cachedClient.client
        }
        let client = try FullBackupWebDAVClient(connection: connection)
        cachedClient = (connection, client)
        return client
    }

    // MARK: - Backup

    func backup(
        connection: FullBackupConnection,
        device: FullBackupDeviceInfo,
        defaultsData: Data,
        secretsPassphrase: String? = nil,
        selection: FullBackupSelection = .all,
        progress: (@Sendable (FullBackupProgress) -> Void)? = nil
    ) async throws -> FullBackupSnapshotSummary {
        let backupStarted = SourcePerfTrace.now
        try Task.checkCancellation()
        let client = try clientFor(connection)
        let devicePath = try Self.deviceDirectory(device.deviceId)
        let initialPointer = try await fetchPointerState(client: client, deviceId: device.deviceId)
        let previous = initialPointer.manifest
        if previous == nil {
            let directoriesStarted = SourcePerfTrace.now
            try await client.ensureDirectories([
                FullBackupConstants.objectsDirectory,
                devicePath,
                devicePath + "/snapshots",
            ])
            SourcePerfTrace.record("fullBackup.directories", "created", since: directoriesStarted, thresholdMs: 50)
        }

        // A current manifest already names every object this device needs. Listing the whole
        // shared objects collection is only useful on a first backup to reuse objects uploaded
        // by another device; later backups upload only new or changed hashes directly.
        var remoteObjects = Set<String>()
        if let previous {
            for file in previous.files {
                if let chunks = file.chunks {
                    for chunk in chunks { remoteObjects.insert(chunk.sha256) }
                } else {
                    remoteObjects.insert(file.sha256)
                }
            }
        } else {
            let remoteStarted = SourcePerfTrace.now
            remoteObjects = try await remoteObjectHashes(client: client)
            SourcePerfTrace.record("fullBackup.objects", "first-backup", since: remoteStarted, thresholdMs: 50)
        }

        let passphrase = secretsPassphrase.flatMap { $0.isEmpty ? nil : $0 }
        var secretsDigest: String?
        var secretsKeyVerifier: String?
        var secretsSalt: Data?
        var secretsIterationsUsed: Int?
        var reusedSecretsEntry: FullBackupManifest.FileEntry?
        var secretsItems: [FullBackupCollectedItem] = []
        if let passphrase {
            let plaintext: Data
            do {
                plaintext = try FullBackupSecrets.collectPlaintext(roots: roots)
            } catch {
                AppLogger.error("Full backup: secrets collection failed", error: error)
                throw error
            }
            let digest = FullBackupDigest.sha256Hex(plaintext)
            secretsDigest = digest
            if let previous, previous.secretsDigest == digest,
               let old = previous.files.first(where: { $0.isGeneratedSecrets }),
               let oldSalt = previous.secretsSalt,
               let oldIterations = previous.secretsIterations,
               let oldVerifier = previous.secretsKeyVerifier,
               FullBackupSecretCipher.matches(
                   passphrase: passphrase, salt: oldSalt,
                   iterations: oldIterations, verifier: oldVerifier
               ) {
                reusedSecretsEntry = old
                secretsKeyVerifier = oldVerifier
                secretsSalt = oldSalt
                secretsIterationsUsed = oldIterations
            } else {
                let material = try FullBackupSecretCipher.makeKeyMaterial(
                    passphrase: passphrase, iterations: secretsIterations
                )
                let encrypted = try FullBackupSecretCipher.encrypt(plaintext, keyMaterial: material)
                secretsItems.append(FullBackupCatalog.generatedSecretsItem(data: encrypted))
                secretsKeyVerifier = material.verifier
                secretsSalt = material.salt
                secretsIterationsUsed = material.iterations
            }
        }

        try Task.checkCancellation()
        let localWritesStarted = SourcePerfTrace.now
        try await waitForLocalWrites()
        SourcePerfTrace.record("fullBackup.localWrites", "landed", since: localWritesStarted, thresholdMs: 50)

        let scanStarted = SourcePerfTrace.now
        var items = try FullBackupCatalog.collectFileItems(roots: roots, selection: selection)
        items.append(FullBackupCatalog.generatedDefaultsItem(data: defaultsData))
        items.append(contentsOf: secretsItems)
        items.sort { $0.path < $1.path }

        let previousByPath: [String: FullBackupManifest.FileEntry]
        if let previous {
            previousByPath = Dictionary(
                previous.files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first }
            )
        } else {
            previousByPath = [:]
        }

        var entries: [FullBackupManifest.FileEntry] = []
        var uploads: [String: UploadItem] = [:]
        var totalBytes: Int64 = 0

        for item in items {
            let sha: String
            let chunks: [FullBackupManifest.FileEntry.Chunk]?
            if let old = previousByPath[item.path], old.kind == item.kind, old.size == item.size,
               item.kind == .defaultsPList
                    || (old.modifiedAtMillis != nil && old.modifiedAtMillis == item.modifiedAtMillis) {
                sha = old.sha256
                chunks = old.chunks
            } else if let data = item.data {
                sha = FullBackupDigest.sha256Hex(data)
                chunks = nil
            } else if let fileURL = item.fileURL {
                do {
                    let digest = try FullBackupDigest.digest(fileAt: fileURL, chunking: chunking)
                    sha = digest.sha256
                    chunks = digest.chunks
                } catch {
                    AppLogger.error("Full backup: could not read \(item.path)", error: error)
                    throw error
                }
            } else {
                throw FullBackupError.invalidManifest
            }

            let entry = FullBackupManifest.FileEntry(
                path: item.path,
                kind: item.kind,
                size: item.size,
                sha256: sha,
                modifiedAtMillis: item.modifiedAtMillis,
                chunks: chunks
            )
            entries.append(entry)
            totalBytes += item.size

            if let chunks {
                var offset: Int64 = 0
                for chunk in chunks {
                    if !remoteObjects.contains(chunk.sha256), uploads[chunk.sha256] == nil,
                       let fileURL = item.fileURL {
                        uploads[chunk.sha256] = UploadItem(
                            sha256: chunk.sha256,
                            path: item.path,
                            source: .chunk(fileURL, offset: offset, size: chunk.size, sha256: chunk.sha256)
                        )
                    }
                    offset += chunk.size
                }
            } else if !remoteObjects.contains(sha), uploads[sha] == nil {
                if let data = item.data {
                    uploads[sha] = UploadItem(sha256: sha, path: item.path, source: .data(data))
                } else if let fileURL = item.fileURL {
                    uploads[sha] = UploadItem(sha256: sha, path: item.path, source: .file(fileURL))
                }
            }
        }

        if let reusedSecretsEntry {
            entries.append(reusedSecretsEntry)
            entries.sort { $0.path < $1.path }
            totalBytes += reusedSecretsEntry.size
        }
        SourcePerfTrace.record(
            "fullBackup.scan",
            "files=\(entries.count) bytes=\(totalBytes) uploads=\(uploads.count)",
            since: scanStarted, thresholdMs: 50
        )

        if let previous, previous.files == entries,
           previous.deviceName == device.deviceName,
           previous.appVersion == device.appVersion,
           previous.appBuild == device.appBuild,
           previous.secretsDigest == secretsDigest,
           previous.secretsKeyVerifier == secretsKeyVerifier,
           previous.secretsSalt == secretsSalt,
           previous.secretsIterations == secretsIterationsUsed {
            AppLogger.sync("full backup: nothing changed", level: .notice)
            return Self.summary(of: previous)
        }

        let uploadStarted = SourcePerfTrace.now
        let orderedUploads = uploads.values.sorted { $0.sha256 < $1.sha256 }
        try await uploadObjects(orderedUploads, client: client, progress: progress)
        if !orderedUploads.isEmpty {
            SourcePerfTrace.record(
                "fullBackup.upload", "objects=\(orderedUploads.count)",
                since: uploadStarted, thresholdMs: 50
            )
        }

        try Task.checkCancellation()
        let snapshotId = UUID()
        let manifest = FullBackupManifest(
            schemaVersion: FullBackupConstants.schemaVersion,
            snapshotId: snapshotId,
            deviceId: device.deviceId,
            deviceName: device.deviceName,
            appVersion: device.appVersion,
            appBuild: device.appBuild,
            createdAt: Date(),
            files: entries,
            totalBytes: totalBytes,
            secretsDigest: secretsDigest,
            secretsKeyVerifier: secretsKeyVerifier,
            secretsSalt: secretsSalt,
            secretsIterations: secretsIterationsUsed
        )
        let snapshotFile = Self.snapshotFileName(snapshotId)
        let manifestData: Data
        do {
            manifestData = try FullBackupCoding.encoder.encode(manifest)
        } catch {
            AppLogger.error("Full backup: manifest encoding failed", error: error)
            throw error
        }
        try await client.putData(
            manifestData, path: devicePath + "/snapshots/" + snapshotFile
        )
        let pointer = FullBackupDevicePointer(
            schemaVersion: FullBackupConstants.schemaVersion,
            snapshotId: snapshotId,
            snapshotFile: snapshotFile
        )
        let pointerData: Data
        do {
            pointerData = try FullBackupCoding.encoder.encode(pointer)
        } catch {
            AppLogger.error("Full backup: pointer encoding failed", error: error)
            throw error
        }
        let publishStarted = SourcePerfTrace.now
        let publishedManifest: FullBackupManifest
        do {
            publishedManifest = try await publishPointer(
                client: client, deviceId: device.deviceId, devicePath: devicePath,
                manifest: manifest, pointerData: pointerData,
                initialPointer: initialPointer, baseSnapshotId: previous?.snapshotId
            )
        } catch {
            AppLogger.error("Full backup: current pointer could not be published", error: error)
            throw error
        }
        SourcePerfTrace.record(
            "fullBackup.pointer", "snapshot=\(publishedManifest.snapshotId.uuidString)",
            since: publishStarted, thresholdMs: 50
        )
        AppLogger.sync(
            "full backup complete files=\(entries.count) bytes=\(totalBytes) uploaded=\(orderedUploads.count) current=\(publishedManifest.snapshotId.uuidString)",
            level: .notice
        )
        if previous != nil {
            let cleanupStarted = SourcePerfTrace.now
            do {
                let pruned = try await pruneSnapshots(client: client, deviceId: device.deviceId)
                AppLogger.sync("full backup: pruned snapshots=\(pruned)", level: .notice)
            } catch {
                // The snapshot is already current; a failed cleanup must not turn it into a
                // failed backup. Old manifests/objects are only reclaimed on the next run.
                AppLogger.error("Full backup: snapshot retention failed", error: error)
            }
            let now = Date()
            let lastGC = stateStore.lastGarbageCollectionDate()
            let gcDue = lastGC.map { now.timeIntervalSince($0) >= garbageCollectionInterval } ?? true
            if gcDue {
                do {
                    if try await garbageCollectObjects(client: client) {
                        stateStore.recordGarbageCollection(at: now)
                    } else {
                        AppLogger.sync("full backup: garbage collection deferred", level: .notice)
                    }
                } catch {
                    AppLogger.error("Full backup: garbage collection failed", error: error)
                }
            } else {
                AppLogger.sync("full backup: garbage collection not due", level: .notice)
            }
            SourcePerfTrace.record("fullBackup.cleanup", gcDue ? "gc" : "skipped", since: cleanupStarted, thresholdMs: 50)
        } else {
            // A first backup has no older snapshot of this device to prune; cleanup and
            // unreferenced-object collection run after the next backup.
            AppLogger.sync("full backup: skipped cleanup on first backup", level: .notice)
        }
        SourcePerfTrace.record(
            "fullBackup.backup",
            "files=\(entries.count) bytes=\(totalBytes) uploaded=\(orderedUploads.count)",
            since: backupStarted, thresholdMs: 50
        )
        return Self.summary(of: publishedManifest)
    }

    // MARK: - Uploads and bounded parallelism

    /// Runs `operation` over `elements` with at most `limit` tasks in flight, returning
    /// results in completion order. A thrown error cancels the remaining tasks.
    private nonisolated static func concurrentMap<Element: Sendable, Result: Sendable>(
        _ elements: [Element],
        limit: Int,
        operation: @escaping @Sendable (Element) async throws -> Result
    ) async throws -> [Result] {
        guard !elements.isEmpty else { return [] }
        let bound = max(1, limit)
        var results: [Result] = []
        results.reserveCapacity(elements.count)
        try await withThrowingTaskGroup(of: Result.self) { group in
            var nextIndex = 0
            let initial = min(bound, elements.count)
            while nextIndex < initial {
                let element = elements[nextIndex]
                nextIndex += 1
                group.addTask { try await operation(element) }
            }
            do {
                while let result = try await group.next() {
                    results.append(result)
                    if nextIndex < elements.count {
                        let element = elements[nextIndex]
                        nextIndex += 1
                        group.addTask { try await operation(element) }
                    }
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
        return results
    }

    /// Uploads unique content-addressed objects through a bounded task group. The caller
    /// has already collapsed equal hashes, so no object is written twice by this backup.
    /// A failure cancels the remaining uploads, and no manifest or pointer is published.
    private func uploadObjects(
        _ uploads: [UploadItem],
        client: FullBackupWebDAVClient,
        progress: (@Sendable (FullBackupProgress) -> Void)?
    ) async throws {
        let total = uploads.count
        guard total > 0 else { return }
        progress?(FullBackupProgress(phase: .uploading(
            completed: 0, total: total, name: uploads[0].path
        )))

        var nextIndex = 0
        var completedCount = 0
        try await withThrowingTaskGroup(of: String.self) { group in
            let initial = min(uploadConcurrency, total)
            while nextIndex < initial {
                let item = uploads[nextIndex]
                nextIndex += 1
                group.addTask { [client] in
                    try await Self.upload(item, client: client)
                    return item.path
                }
            }
            while let path = try await group.next() {
                completedCount += 1
                progress?(FullBackupProgress(phase: .uploading(
                    completed: max(0, completedCount - 1), total: total, name: path
                )))
                if nextIndex < total {
                    let item = uploads[nextIndex]
                    nextIndex += 1
                    group.addTask { [client] in
                        try await Self.upload(item, client: client)
                        return item.path
                    }
                }
            }
        }
        progress?(FullBackupProgress(phase: .uploading(
            completed: total, total: total, name: ""
        )))
    }

    private nonisolated static func upload(
        _ item: UploadItem,
        client: FullBackupWebDAVClient
    ) async throws {
        try Task.checkCancellation()
        let remotePath = objectPath(item.sha256)
        do {
            switch item.source {
            case .data(let data):
                try await client.putData(data, path: remotePath)
            case .file(let fileURL):
                try await client.putFile(at: fileURL, path: remotePath)
            case .chunk(let fileURL, let offset, let size, let sha256):
                try Task.checkCancellation()
                let data = try FullBackupDigest.readChunk(from: fileURL, offset: offset, size: size)
                guard FullBackupDigest.sha256Hex(data) == sha256 else {
                    throw FullBackupError.checksumMismatch
                }
                try Task.checkCancellation()
                try await client.putData(data, path: remotePath)
            }
        } catch {
            if error is CancellationError || Task.isCancelled
                || (error as? URLError)?.code == .cancelled {
                throw error
            }
            AppLogger.error("Full backup: upload failed", error: error,
                            context: ["path": item.path, "object": item.sha256])
            throw error
        }
    }

    /// Publishes `current.json` with HTTP preconditions (`If-None-Match: *` for a new
    /// pointer, `If-Match` for an update), using the entity tag read alongside the backup's
    /// base pointer. A 412 resolves a concurrent backup by keeping the snapshot with the
    /// newer `createdAt` (ties keep the remote snapshot). Servers without file ETags use
    /// the unconditional write plus read-back path. Up to three attempts are made.
    private func publishPointer(
        client: FullBackupWebDAVClient,
        deviceId: String,
        devicePath: String,
        manifest: FullBackupManifest,
        pointerData: Data,
        initialPointer: PointerState,
        baseSnapshotId: UUID?
    ) async throws -> FullBackupManifest {
        guard initialPointer.conditional else {
            return try await publishPointerUnconditionally(
                client: client, deviceId: deviceId, pointerPath: devicePath + "/current.json",
                manifest: manifest, pointerData: pointerData, baseSnapshotId: baseSnapshotId
            )
        }
        let pointerPath = devicePath + "/current.json"
        var state = initialPointer
        for _ in 0..<3 {
            try Task.checkCancellation()
            let result = try await client.putData(
                pointerData, path: pointerPath, precondition: state.precondition
            )
            if result == .written {
                AppLogger.sync("full backup: pointer published conditionally", level: .notice)
                return manifest
            }
            let latest = try await fetchPointerState(client: client, deviceId: deviceId)
            guard latest.conditional else {
                return try await publishPointerUnconditionally(
                    client: client, deviceId: deviceId, pointerPath: pointerPath,
                    manifest: manifest, pointerData: pointerData, baseSnapshotId: baseSnapshotId
                )
            }
            guard let current = latest.manifest else {
                if state.manifest == nil {
                    // The server rejected If-None-Match even though no pointer is visible;
                    // fall back to the unconditional write with read-back verification.
                    return try await publishPointerUnconditionally(
                        client: client, deviceId: deviceId, pointerPath: pointerPath,
                        manifest: manifest, pointerData: pointerData, baseSnapshotId: baseSnapshotId
                    )
                }
                state = latest
                continue
            }
            if current.snapshotId == manifest.snapshotId { return manifest }
            if current.createdAt >= manifest.createdAt {
                AppLogger.sync(
                    "full backup: concurrent backup won the pointer; kept snapshot \(current.snapshotId.uuidString)",
                    level: .notice
                )
                return current
            }
            AppLogger.sync(
                "full backup: concurrent backup conflict; publishing newer snapshot \(manifest.snapshotId.uuidString)",
                level: .notice
            )
            state = latest
        }
        throw FullBackupError.manifestChanged
    }

    /// Fallback for WebDAV servers that do not expose file ETags: compare the visible
    /// pointer before the write and read it back afterwards so a racing writer is noticed.
    private func publishPointerUnconditionally(
        client: FullBackupWebDAVClient,
        deviceId: String,
        pointerPath: String,
        manifest: FullBackupManifest,
        pointerData: Data,
        baseSnapshotId: UUID?
    ) async throws -> FullBackupManifest {
        for _ in 0..<3 {
            try Task.checkCancellation()
            if let current = try await fetchCurrentPointer(client: client, deviceId: deviceId),
               current.snapshotId != manifest.snapshotId,
               current.snapshotId != baseSnapshotId {
                let remote = try await fetchManifest(
                    client: client, deviceId: deviceId, pointer: current
                )
                if remote.createdAt >= manifest.createdAt {
                    AppLogger.sync(
                        "full backup: concurrent backup conflict; kept newer snapshot \(remote.snapshotId.uuidString)",
                        level: .notice
                    )
                    return remote
                }
                AppLogger.sync(
                    "full backup: concurrent backup conflict; publishing newer snapshot \(manifest.snapshotId.uuidString)",
                    level: .notice
                )
            }

            try await client.putData(pointerData, path: pointerPath)
            guard let after = try await fetchCurrentPointer(client: client, deviceId: deviceId) else {
                continue
            }
            if after.snapshotId == manifest.snapshotId { return manifest }
            let remote = try await fetchManifest(client: client, deviceId: deviceId, pointer: after)
            if remote.createdAt >= manifest.createdAt {
                AppLogger.sync(
                    "full backup: concurrent backup won the pointer; kept snapshot \(remote.snapshotId.uuidString)",
                    level: .notice
                )
                return remote
            }
            AppLogger.sync(
                "full backup: pointer overwritten by older snapshot; retrying publish",
                level: .notice
            )
        }
        throw FullBackupError.manifestChanged
    }

    // MARK: - Listing

    func snapshots(connection: FullBackupConnection) async throws -> [FullBackupSnapshotSummary] {
        let client = try clientFor(connection)
        let entries = try await client.list(path: FullBackupConstants.devicesDirectory)
        var result: [FullBackupSnapshotSummary] = []
        for entry in entries where entry.isDirectory {
            let deviceId = entry.url.lastPathComponent
            guard Self.isSafeDeviceId(deviceId) else { continue }
            if let manifest = try await fetchCurrentManifest(client: client, deviceId: deviceId) {
                result.append(Self.summary(of: manifest))
            }
        }
        return result.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.deviceName.localizedStandardCompare($1.deviceName) == .orderedAscending
        }
    }

    // MARK: - Restore staging

    /// Downloads and verifies the objects of `summary` into the resumable staging area
    /// and marks it pending for the next launch. Does not modify any store or data file.
    /// Objects verified by an earlier interrupted attempt are reused.
    @discardableResult
    func stageRestore(
        connection: FullBackupConnection,
        summary: FullBackupSnapshotSummary,
        secretsPassphrase: String? = nil,
        progress: (@Sendable (FullBackupProgress) -> Void)? = nil
    ) async throws -> FullBackupManifest {
        let restoreStarted = SourcePerfTrace.now
        let fileManager = FileManager.default
        let pendingURL = FullBackupRestoreStore.pendingURL(roots: roots)
        guard !fileManager.fileExists(atPath: pendingURL.path) else {
            throw FullBackupError.restoreAlreadyPending
        }
        guard Self.isSafeDeviceId(summary.deviceId) else { throw FullBackupError.unsafePath }

        let client = try clientFor(connection)
        guard let manifest = try await fetchCurrentManifest(client: client, deviceId: summary.deviceId) else {
            throw FullBackupError.manifestNotFound
        }
        guard manifest.snapshotId == summary.snapshotId else {
            throw FullBackupError.manifestChanged
        }
        try Self.validate(manifest: manifest, roots: roots)

        var objectOrder: [String] = []
        var objectSizes: [String: Int64] = [:]
        var chunkedFileBytes: Int64 = 0
        for file in manifest.files {
            if let chunks = file.chunks {
                chunkedFileBytes += file.size
                for chunk in chunks where objectSizes[chunk.sha256] == nil {
                    objectSizes[chunk.sha256] = chunk.size
                    objectOrder.append(chunk.sha256)
                }
            } else if objectSizes[file.sha256] == nil {
                objectSizes[file.sha256] = file.size
                objectOrder.append(file.sha256)
            }
        }
        let totalDownloadBytes = objectOrder.reduce(Int64(0)) { $0 + (objectSizes[$1] ?? 0) }
        try ensureAvailableSpace(required: totalDownloadBytes + chunkedFileBytes + 16 * 1_024 * 1_024)

        let stagingId = FullBackupRestoreStore.resumableStagingId
        let staging = FullBackupRestoreStore.stagingDirectory(roots: roots, id: stagingId)
        try fileManager.createDirectory(
            at: staging.appendingPathComponent("objects", isDirectory: true),
            withIntermediateDirectories: true
        )

        var completed: Int64 = 0
        var pendingDownloads: [DownloadTask] = []
        progress?(FullBackupProgress(phase: .downloading(
            completedBytes: 0, totalBytes: totalDownloadBytes
        )))
        for (index, sha) in objectOrder.enumerated() {
            try Task.checkCancellation()
            guard let objectSize = objectSizes[sha] else { throw FullBackupError.invalidManifest }
            let destination = FullBackupRestoreStore.objectURL(in: staging, sha256: sha)
            if let existing = try reusableObject(at: destination, sha256: sha, expectedSize: objectSize) {
                completed += existing
                continue
            }
            pendingDownloads.append(DownloadTask(
                index: index, sha256: sha, size: objectSize, destination: destination
            ))
        }
        if !pendingDownloads.isEmpty {
            progress?(FullBackupProgress(phase: .downloading(
                completedBytes: completed, totalBytes: totalDownloadBytes
            )))
            try await withThrowingTaskGroup(of: Int64.self) { group in
                var nextIndex = 0
                let initial = min(downloadConcurrency, pendingDownloads.count)
                while nextIndex < initial {
                    let task = pendingDownloads[nextIndex]
                    nextIndex += 1
                    group.addTask { [client] in
                        try await Self.downloadObject(task, client: client)
                        return task.size
                    }
                }
                do {
                    while let downloadedSize = try await group.next() {
                        completed += downloadedSize
                        progress?(FullBackupProgress(phase: .downloading(
                            completedBytes: completed, totalBytes: totalDownloadBytes
                        )))
                        if nextIndex < pendingDownloads.count {
                            let task = pendingDownloads[nextIndex]
                            nextIndex += 1
                            group.addTask { [client] in
                                try await Self.downloadObject(task, client: client)
                                return task.size
                            }
                        }
                    }
                } catch {
                    group.cancelAll()
                    throw error
                }
            }
        }
        progress?(FullBackupProgress(phase: .downloading(
            completedBytes: totalDownloadBytes, totalBytes: totalDownloadBytes
        )))

        // Chunked files are assembled into verified whole files under `assembled/`.
        for entry in manifest.files {
            try Task.checkCancellation()
            guard let chunks = entry.chunks else { continue }
            let assembled = FullBackupRestoreStore.assembledURL(in: staging, sha256: entry.sha256)
            if try reusableObject(at: assembled, sha256: entry.sha256, expectedSize: entry.size) != nil {
                continue
            }
            try assembleChunks(
                chunks, staging: staging, destination: assembled,
                expectedSHA: entry.sha256, expectedSize: entry.size
            )
        }

        try Task.checkCancellation()
        if let secretsEntry = manifest.files.first(where: { $0.isGeneratedSecrets }) {
            guard let passphrase = secretsPassphrase, !passphrase.isEmpty else {
                throw FullBackupError.passphraseRequired
            }
            let secretURL = FullBackupRestoreStore.objectURL(
                in: staging, sha256: secretsEntry.sha256
            )
            let encrypted: Data
            do {
                encrypted = try Data(contentsOf: secretURL)
            } catch {
                AppLogger.error("Full backup: staged secrets missing", error: error)
                throw FullBackupError.missingObject
            }
            let plaintext = try FullBackupSecretCipher.decrypt(encrypted, passphrase: passphrase)
            _ = try FullBackupSecrets.decodePlaintext(plaintext)
        }
        SourcePerfTrace.record(
            "fullBackup.restore.stage",
            "files=\(manifest.files.count) bytes=\(totalDownloadBytes)",
            since: restoreStarted, thresholdMs: 50
        )
        let pending = FullBackupPendingRestore(
            schemaVersion: FullBackupConstants.schemaVersion,
            stagingId: stagingId,
            manifest: manifest
        )
        let data: Data
        do {
            data = try FullBackupCoding.encoder.encode(pending)
        } catch {
            AppLogger.error("Full backup: pending restore encoding failed", error: error)
            throw error
        }
        try fileManager.createDirectory(
            at: FullBackupRestoreStore.directory(roots: roots), withIntermediateDirectories: true
        )
        try data.write(to: pendingURL, options: .atomic)
        AppLogger.sync(
            "full backup staged restore files=\(manifest.files.count) bytes=\(totalDownloadBytes)",
            level: .notice
        )
        return manifest
    }

    // MARK: - Staging helpers

    private nonisolated static func downloadObject(
        _ task: DownloadTask,
        client: FullBackupWebDAVClient
    ) async throws {
        try Task.checkCancellation()
        let downloaded = try await client.downloadFile(
            path: objectPath(task.sha256), to: task.destination
        )
        guard downloaded else {
            AppLogger.error("Full backup: object missing", context: [
                "object": task.sha256, "index": task.index,
            ])
            throw FullBackupError.missingObject
        }
        let actual = try FullBackupDigest.sha256Hex(fileAt: task.destination)
        let size = try FullBackupDigest.fileSize(at: task.destination)
        guard actual == task.sha256, size == task.size else {
            AppLogger.error("Full backup: object checksum mismatch", context: [
                "object": task.sha256, "index": task.index,
            ])
            removeStagedItem(task.destination)
            throw FullBackupError.checksumMismatch
        }
    }

    private nonisolated static func removeStagedItem(_ url: URL) {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            AppLogger.error("Full backup: temporary file cleanup failed", error: error)
        }
    }

    /// Returns the file's size when an already staged object has the expected digest and
    /// size; removes an invalid file and returns nil when it must be downloaded again.
    private func reusableObject(at url: URL, sha256: String, expectedSize: Int64) throws -> Int64? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        do {
            let size = try FullBackupDigest.fileSize(at: url)
            let actual = try FullBackupDigest.sha256Hex(fileAt: url)
            if actual == sha256, size == expectedSize { return size }
        } catch {
            AppLogger.error("Full backup: staged object could not be verified", error: error)
        }
        removeItem(url)
        return nil
    }

    private func assembleChunks(
        _ chunks: [FullBackupManifest.FileEntry.Chunk],
        staging: URL,
        destination: URL,
        expectedSHA: String,
        expectedSize: Int64
    ) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".assemble-\(UUID().uuidString)", isDirectory: false)
        guard fileManager.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let writer = try FileHandle(forWritingTo: temporary)
            do {
                for chunk in chunks {
                    try Task.checkCancellation()
                    let chunkURL = FullBackupRestoreStore.objectURL(in: staging, sha256: chunk.sha256)
                    let chunkData: Data
                    do {
                        chunkData = try Data(contentsOf: chunkURL, options: .mappedIfSafe)
                    } catch {
                        AppLogger.error("Full backup: staged chunk missing while assembling", error: error,
                                        context: ["object": chunk.sha256])
                        throw FullBackupError.missingObject
                    }
                    try writer.write(contentsOf: chunkData)
                }
                try writer.close()
            } catch {
                do { try writer.close() } catch {
                    AppLogger.error("Full backup: chunk writer close failed", error: error)
                }
                throw error
            }
            let actual = try FullBackupDigest.sha256Hex(fileAt: temporary)
            let size = try FullBackupDigest.fileSize(at: temporary)
            guard actual == expectedSHA, size == expectedSize else {
                AppLogger.error("Full backup: assembled file checksum mismatch", context: [
                    "object": expectedSHA,
                ])
                throw FullBackupError.checksumMismatch
            }
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(
                    destination, withItemAt: temporary, backupItemName: nil, options: []
                )
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            removeItem(temporary)
            throw error
        }
    }

    private func ensureAvailableSpace(required: Int64) throws {
        do {
            let values = try roots.applicationSupport.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            )
            if let available = values.volumeAvailableCapacityForImportantUsage,
               available > 0, available < required {
                AppLogger.error("Full backup: not enough free space", context: [
                    "required": required, "available": available,
                ])
                throw FullBackupError.insufficientStorage
            }
        } catch let error as FullBackupError {
            throw error
        } catch {
            AppLogger.error("Full backup: available space could not be read", error: error)
        }
    }

    private func removeItem(_ url: URL) {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            AppLogger.error("Full backup: temporary file cleanup failed", error: error)
        }
    }

    // MARK: - Retention and cleanup

    /// Keeps the newest `retentionCount` snapshot manifests for this device plus the
    /// snapshot the server's live pointer currently selects, and returns how many
    /// manifests were deleted. A manifest that cannot be read stops pruning for this run.
    private func pruneSnapshots(
        client: FullBackupWebDAVClient,
        deviceId: String
    ) async throws -> Int {
        let snapshotsPath = try Self.deviceDirectory(deviceId) + "/snapshots"
        let entries = try await client.list(path: snapshotsPath)
        let files = entries.filter {
            !$0.isDirectory && Self.isSnapshotManifestName($0.url.lastPathComponent)
        }
        guard files.count > retentionCount else { return 0 }
        let names = files.map { $0.url.lastPathComponent }
        let records = try await Self.concurrentMap(names, limit: metadataConcurrency) { file -> ManifestRecord? in
            guard let data = try await client.getData(path: snapshotsPath + "/" + file) else {
                return nil
            }
            let manifest = try FullBackupCoding.decoder.decode(FullBackupManifest.self, from: data)
            return ManifestRecord(file: file, createdAt: manifest.createdAt)
        }.compactMap { $0 }
        guard records.count > retentionCount else { return 0 }
        let liveCurrent = try await fetchCurrentPointer(client: client, deviceId: deviceId)?.snapshotFile
        let currentFile = liveCurrent ?? ""
        let sorted = records.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            if $0.file == currentFile { return true }
            if $1.file == currentFile { return false }
            return $0.file > $1.file
        }
        var keep = Set(sorted.prefix(retentionCount).map(\.file))
        if !currentFile.isEmpty { keep.insert(currentFile) }
        var deleted = 0
        for item in sorted where !keep.contains(item.file) {
            // A concurrent backup may publish this manifest while pruning scans the
            // others; never delete the live pointer's snapshot.
            if let live = try await fetchCurrentPointer(client: client, deviceId: deviceId)?.snapshotFile,
               live == item.file {
                continue
            }
            try await client.delete(path: snapshotsPath + "/" + item.file)
            deleted += 1
        }
        return deleted
    }

    /// Deletes object files no retained snapshot on any device references. Scans device
    /// pointers, collections and manifests with bounded concurrency. Aborts without
    /// deleting when a manifest cannot be read, a live pointer's manifest was not
    /// scanned, a pointer moved during the scan (a concurrent backup), or an object lacks
    /// a usable timestamp; objects younger than the grace period are left for an in-flight
    /// backup. Returns true only when the scan completed and any stale objects were removed.
    private func garbageCollectObjects(client: FullBackupWebDAVClient) async throws -> Bool {
        let deviceEntries = try await client.list(path: FullBackupConstants.devicesDirectory)
        let deviceIds = deviceEntries.compactMap { entry -> String? in
            guard entry.isDirectory else { return nil }
            let deviceId = entry.url.lastPathComponent
            return Self.isSafeDeviceId(deviceId) ? deviceId : nil
        }
        let scans = try await Self.concurrentMap(deviceIds, limit: metadataConcurrency) { [self] deviceId in
            let snapshotsPath = try FullBackupEngine.deviceDirectory(deviceId) + "/snapshots"
            async let pointerTask = self.fetchCurrentPointer(client: client, deviceId: deviceId)
            async let entriesTask = client.list(path: snapshotsPath)
            let (pointer, entries) = try await (pointerTask, entriesTask)
            let manifestFiles = entries.filter {
                !$0.isDirectory
                    && FullBackupEngine.isSnapshotManifestName($0.url.lastPathComponent)
            }.map { $0.url.lastPathComponent }
            return DeviceScan(
                deviceId: deviceId, snapshotsPath: snapshotsPath,
                pointerFile: pointer?.snapshotFile, manifestFiles: manifestFiles
            )
        }

        var pointersBefore: [String: String] = [:]
        var pointerManifests = Set<String>()
        var tasks: [ManifestTask] = []
        for scan in scans {
            if let file = scan.pointerFile {
                pointersBefore[scan.deviceId] = file
                pointerManifests.insert(scan.snapshotsPath + "/" + file)
            }
            for file in scan.manifestFiles {
                tasks.append(ManifestTask(
                    snapshotsPath: scan.snapshotsPath, file: file,
                    path: scan.snapshotsPath + "/" + file
                ))
            }
        }

        let scanResults = try await Self.concurrentMap(tasks, limit: metadataConcurrency) { task -> ManifestScanResult in
            guard let data = try await client.getData(path: task.path) else {
                return .missing
            }
            do {
                let manifest = try FullBackupCoding.decoder.decode(
                    FullBackupManifest.self, from: data
                )
                var hashes = Set<String>()
                for fileEntry in manifest.files {
                    if let chunks = fileEntry.chunks {
                        for chunk in chunks { hashes.insert(chunk.sha256) }
                    } else {
                        hashes.insert(fileEntry.sha256)
                    }
                }
                return .scanned(path: task.path, referenced: hashes)
            } catch {
                AppLogger.error("Full backup: cleanup skipped; manifest unreadable", error: error,
                                context: ["file": task.file])
                return .unreadable
            }
        }
        var referenced = Set<String>()
        var scannedManifests = Set<String>()
        for result in scanResults {
            switch result {
            case .scanned(let path, let hashes):
                scannedManifests.insert(path)
                referenced.formUnion(hashes)
            case .unreadable:
                return false
            case .missing:
                continue
            }
        }
        guard !scannedManifests.isEmpty,
              pointerManifests.isSubset(of: scannedManifests) else { return false }
        let pointersAfter = try await pointerFilesByDevice(client: client)
        guard pointersAfter == pointersBefore else {
            AppLogger.sync("full backup: cleanup skipped; a device pointer changed during scan", level: .notice)
            return false
        }

        let objectEntries = try await client.list(path: FullBackupConstants.objectsDirectory)
        let now = Date()
        let staleNames = objectEntries.compactMap { entry -> String? in
            guard !entry.isDirectory else { return nil }
            let name = entry.url.lastPathComponent
            guard FullBackupEngine.isSHA256Name(name), !referenced.contains(name) else { return nil }
            guard let lastModified = entry.lastModified.flatMap(FullBackupEngine.parseHTTPDate),
                  now.timeIntervalSince(lastModified) >= garbageCollectionGrace else { return nil }
            return name
        }
        try await Self.concurrentMap(staleNames, limit: metadataConcurrency) { name in
            try await client.delete(path: FullBackupEngine.objectPath(name))
        }
        return true
    }

    private func pointerFilesByDevice(client: FullBackupWebDAVClient) async throws -> [String: String] {
        let deviceEntries = try await client.list(path: FullBackupConstants.devicesDirectory)
        let deviceIds = deviceEntries.compactMap { entry -> String? in
            guard entry.isDirectory else { return nil }
            let deviceId = entry.url.lastPathComponent
            return Self.isSafeDeviceId(deviceId) ? deviceId : nil
        }
        let results = try await Self.concurrentMap(deviceIds, limit: metadataConcurrency) { [self] deviceId in
            (deviceId, try await self.fetchCurrentPointer(client: client, deviceId: deviceId)?.snapshotFile)
        }
        var pointers: [String: String] = [:]
        for (deviceId, file) in results {
            if let file { pointers[deviceId] = file }
        }
        return pointers
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }

    static func isSnapshotManifestName(_ name: String) -> Bool {
        isSafeFileName(name)
            && name.hasPrefix(FullBackupConstants.snapshotFileNamePrefix)
            && name.hasSuffix(".json")
    }

    // MARK: - Remote manifests

    /// Reads the device's current snapshot and the write precondition that protects it.
    /// The ETag is read before the pointer body on an existing pointer: if a concurrent
    /// writer changes the pointer in between, the tag is stale and the conditional PUT
    /// fails with 412 instead of overwriting the newer snapshot.
    private func fetchPointerState(
        client: FullBackupWebDAVClient,
        deviceId: String
    ) async throws -> PointerState {
        let devicePath = try Self.deviceDirectory(deviceId)
        let pointerPath = devicePath + "/current.json"
        switch try await client.entityTag(path: pointerPath) {
        case .unsupported:
            let manifest = try await fetchCurrentManifest(client: client, deviceId: deviceId)
            return PointerState(manifest: manifest, precondition: .none, conditional: false)
        case .missing:
            return PointerState(manifest: nil, precondition: .ifNoneMatch("*"), conditional: true)
        case .etag(let tag):
            guard let pointer = try await fetchCurrentPointer(client: client, deviceId: deviceId) else {
                return PointerState(manifest: nil, precondition: .ifNoneMatch("*"), conditional: true)
            }
            let manifest = try await fetchManifest(client: client, deviceId: deviceId, pointer: pointer)
            return PointerState(manifest: manifest, precondition: .ifMatch(tag), conditional: true)
        }
    }

    private func fetchCurrentPointer(
        client: FullBackupWebDAVClient,
        deviceId: String
    ) async throws -> FullBackupDevicePointer? {
        let devicePath = try Self.deviceDirectory(deviceId)
        guard let pointerData = try await client.getData(path: devicePath + "/current.json") else {
            return nil
        }
        let pointer: FullBackupDevicePointer
        do {
            pointer = try FullBackupCoding.decoder.decode(FullBackupDevicePointer.self, from: pointerData)
        } catch {
            AppLogger.error("Full backup: current pointer could not be decoded", error: error)
            throw FullBackupError.invalidManifest
        }
        guard pointer.schemaVersion <= FullBackupConstants.schemaVersion else {
            throw FullBackupError.unsupportedSchema(pointer.schemaVersion)
        }
        guard Self.isSafeFileName(pointer.snapshotFile) else {
            throw FullBackupError.unsafePath
        }
        return pointer
    }

    private func fetchManifest(
        client: FullBackupWebDAVClient,
        deviceId: String,
        pointer: FullBackupDevicePointer
    ) async throws -> FullBackupManifest {
        let devicePath = try Self.deviceDirectory(deviceId)
        let snapshotPath = devicePath + "/snapshots/" + pointer.snapshotFile
        guard let manifestData = try await client.getData(path: snapshotPath) else {
            throw FullBackupError.manifestNotFound
        }
        let manifest: FullBackupManifest
        do {
            manifest = try FullBackupCoding.decoder.decode(FullBackupManifest.self, from: manifestData)
        } catch {
            AppLogger.error("Full backup: manifest could not be decoded", error: error)
            throw FullBackupError.invalidManifest
        }
        if manifest.schemaVersion > FullBackupConstants.schemaVersion {
            throw FullBackupError.unsupportedSchema(manifest.schemaVersion)
        }
        guard manifest.schemaVersion == FullBackupConstants.schemaVersion,
              manifest.snapshotId == pointer.snapshotId else {
            throw FullBackupError.invalidManifest
        }
        return manifest
    }

    private func fetchCurrentManifest(
        client: FullBackupWebDAVClient,
        deviceId: String
    ) async throws -> FullBackupManifest? {
        guard let pointer = try await fetchCurrentPointer(client: client, deviceId: deviceId) else {
            return nil
        }
        return try await fetchManifest(client: client, deviceId: deviceId, pointer: pointer)
    }

    private func remoteObjectHashes(client: FullBackupWebDAVClient) async throws -> Set<String> {
        let entries = try await client.list(path: FullBackupConstants.objectsDirectory)
        var hashes = Set<String>()
        for entry in entries where !entry.isDirectory {
            let name = entry.url.lastPathComponent
            if Self.isSHA256Name(name) { hashes.insert(name) }
        }
        return hashes
    }

    // MARK: - Validation and paths

    static func validate(manifest: FullBackupManifest, roots: FullBackupLocationRoots) throws {
        if manifest.schemaVersion > FullBackupConstants.schemaVersion {
            throw FullBackupError.unsupportedSchema(manifest.schemaVersion)
        }
        guard manifest.schemaVersion == FullBackupConstants.schemaVersion,
              !manifest.files.isEmpty || manifest.totalBytes == 0 else {
            throw FullBackupError.invalidManifest
        }
        var paths = Set<String>()
        var objectSizesByHash: [String: Int64] = [:]
        func recordObject(_ sha: String, size: Int64) throws {
            if let previous = objectSizesByHash[sha], previous != size {
                throw FullBackupError.invalidManifest
            }
            objectSizesByHash[sha] = size
        }
        for entry in manifest.files {
            guard entry.size >= 0, isSHA256Name(entry.sha256),
                  paths.insert(entry.path).inserted else {
                throw FullBackupError.invalidManifest
            }
            switch entry.kind {
            case .defaultsPList:
                guard entry.isGeneratedDefaults, entry.chunks == nil else {
                    throw FullBackupError.invalidManifest
                }
            case .secrets:
                guard entry.isGeneratedSecrets, entry.chunks == nil else {
                    throw FullBackupError.invalidManifest
                }
            case .file:
                guard entry.path != FullBackupConstants.defaultsPath,
                      entry.path != FullBackupConstants.secretsPath else {
                    throw FullBackupError.invalidManifest
                }
                _ = try FullBackupPathResolver.destination(for: entry.path, roots: roots)
            }
            if let chunks = entry.chunks {
                guard entry.kind == .file, !chunks.isEmpty else {
                    throw FullBackupError.invalidManifest
                }
                var sum: Int64 = 0
                for chunk in chunks {
                    guard isSHA256Name(chunk.sha256), chunk.size > 0 else {
                        throw FullBackupError.invalidManifest
                    }
                    let (newSum, overflow) = sum.addingReportingOverflow(chunk.size)
                    guard !overflow else { throw FullBackupError.invalidManifest }
                    sum = newSum
                    try recordObject(chunk.sha256, size: chunk.size)
                }
                guard sum == entry.size else { throw FullBackupError.invalidManifest }
            } else {
                try recordObject(entry.sha256, size: entry.size)
            }
        }
    }

    static func summary(of manifest: FullBackupManifest) -> FullBackupSnapshotSummary {
        FullBackupSnapshotSummary(
            snapshotId: manifest.snapshotId,
            deviceId: manifest.deviceId,
            deviceName: manifest.deviceName,
            appVersion: manifest.appVersion,
            appBuild: manifest.appBuild,
            createdAt: manifest.createdAt,
            totalBytes: manifest.totalBytes,
            fileCount: manifest.files.count,
            includesSecrets: manifest.files.contains(where: \.isGeneratedSecrets)
        )
    }

    static func deviceDirectory(_ deviceId: String) throws -> String {
        guard isSafeDeviceId(deviceId) else { throw FullBackupError.unsafePath }
        return FullBackupConstants.devicesDirectory + "/" + deviceId
    }

    static func objectPath(_ sha256: String) -> String {
        FullBackupConstants.objectsDirectory + "/" + sha256
    }

    static func snapshotFileName(_ id: UUID) -> String {
        FullBackupConstants.snapshotFileNamePrefix + id.uuidString + ".json"
    }

    static func isSafeDeviceId(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
    }

    static func isSHA256Name(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (48...57).contains(scalar.value) || (97...102).contains(scalar.value)
        }
    }
}
