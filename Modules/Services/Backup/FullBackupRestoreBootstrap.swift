import Foundation

/// Applies a staged full backup restore before the app's stores read their files.
///
/// The restore is downloaded and verified while the app is running, then left as a
/// pending marker. The next cold launch calls `applyPendingRestoreIfNeeded()` at the
/// very start of `yuedu_appApp.init()`, before `BookStore`, `GlobalSettings`,
/// `BookSourceStore` or any other store is created, so every store reads the restored data.
enum FullBackupRestoreBootstrap {
    @discardableResult
    static func applyPendingRestoreIfNeeded(
        roots: FullBackupLocationRoots = .live,
        defaults: UserDefaults = .standard,
        defaultsDomainName: String? = nil,
        secretsPassphrase: String? = nil
    ) -> Bool {
        do {
            return try applyPendingRestore(
                roots: roots, defaults: defaults, defaultsDomainName: defaultsDomainName,
                secretsPassphrase: secretsPassphrase
            )
        } catch {
            AppLogger.error("Full backup: pending restore could not be applied", error: error)
            return false
        }
    }

    @discardableResult
    static func applyPendingRestore(
        roots: FullBackupLocationRoots,
        defaults: UserDefaults,
        defaultsDomainName: String? = nil,
        secretsPassphrase: String? = nil
    ) throws -> Bool {
        let applyStarted = SourcePerfTrace.now
        let fileManager = FileManager.default
        let pendingURL = FullBackupRestoreStore.pendingURL(roots: roots)
        guard fileManager.fileExists(atPath: pendingURL.path) else { return false }

        let pendingData: Data
        let pending: FullBackupPendingRestore
        do {
            pendingData = try Data(contentsOf: pendingURL)
            pending = try FullBackupCoding.decoder.decode(
                FullBackupPendingRestore.self, from: pendingData
            )
        } catch {
            AppLogger.error("Full backup: pending restore marker is unreadable", error: error)
            discardUnusablePendingRestore(roots: roots, pendingURL: pendingURL, stagingId: nil)
            throw FullBackupError.invalidManifest
        }
        guard pending.schemaVersion == FullBackupConstants.schemaVersion else {
            discardUnusablePendingRestore(
                roots: roots, pendingURL: pendingURL, stagingId: pending.stagingId
            )
            if pending.schemaVersion > FullBackupConstants.schemaVersion {
                throw FullBackupError.unsupportedSchema(pending.schemaVersion)
            }
            throw FullBackupError.invalidManifest
        }

        let staging = FullBackupRestoreStore.stagingDirectory(
            roots: roots, id: pending.stagingId
        )
        let manifest = pending.manifest

        // Preflight everything before touching a single destination: path safety,
        // object presence and checksums, and the settings plist.
        var filesToInstall: [(source: URL, destination: URL)] = []
        var defaultsData: Data?
        var secretsEncrypted: Data?
        do {
            try FullBackupEngine.validate(manifest: manifest, roots: roots)
            for entry in manifest.files {
                let source: URL
                if entry.chunks != nil {
                    source = FullBackupRestoreStore.assembledURL(
                        in: staging, sha256: entry.sha256
                    )
                } else {
                    source = FullBackupRestoreStore.objectURL(
                        in: staging, sha256: entry.sha256
                    )
                }
                guard fileManager.fileExists(atPath: source.path) else {
                    throw FullBackupError.missingObject
                }
                let actual = try FullBackupDigest.sha256Hex(fileAt: source)
                let size = try FullBackupDigest.fileSize(at: source)
                guard actual == entry.sha256, size == entry.size else {
                    throw FullBackupError.checksumMismatch
                }
                if entry.isGeneratedDefaults {
                    let data = try Data(contentsOf: source)
                    try FullBackupCatalog.validateDefaultsData(data)
                    defaultsData = data
                } else if entry.isGeneratedSecrets {
                    secretsEncrypted = try Data(contentsOf: source)
                } else {
                    let destination = try FullBackupPathResolver.destination(
                        for: entry.path, roots: roots
                    )
                    filesToInstall.append((source, destination))
                }
            }
        } catch {
            discardUnusablePendingRestore(
                roots: roots, pendingURL: pendingURL, stagingId: pending.stagingId
            )
            throw error
        }

        var secretsPayload: FullBackupSecretsPayload?
        if let secretsEncrypted {
            let explicit = secretsPassphrase?.isEmpty == false ? secretsPassphrase : nil
            let passphrase = explicit ?? FullBackupSecretStore.loadPassphrase()
            guard let passphrase, !passphrase.isEmpty else {
                discardUnusablePendingRestore(
                    roots: roots, pendingURL: pendingURL, stagingId: pending.stagingId
                )
                throw FullBackupError.passphraseRequired
            }
            do {
                let plaintext = try FullBackupSecretCipher.decrypt(
                    secretsEncrypted, passphrase: passphrase
                )
                secretsPayload = try FullBackupSecrets.decodePlaintext(plaintext)
            } catch {
                discardUnusablePendingRestore(
                    roots: roots, pendingURL: pendingURL, stagingId: pending.stagingId
                )
                throw error
            }
        }

        // Apply. Individual file installs are atomic replacements; a failure here keeps
        // the pending marker so the next launch can retry.
        for file in filesToInstall {
            try installFile(from: file.source, to: file.destination)
        }
        if let defaultsData {
            try FullBackupCatalog.restoreDefaultsData(
                defaultsData, defaults: defaults, domainName: defaultsDomainName
            )
        }
        if let secretsPayload {
            try FullBackupSecrets.apply(secretsPayload, roots: roots)
        }

        do {
            try fileManager.removeItem(at: pendingURL)
        } catch {
            AppLogger.error("Full backup: pending marker could not be removed", error: error)
        }
        removeStaging(staging)
        SourcePerfTrace.record(
            "fullBackup.restore.apply",
            "files=\(filesToInstall.count) defaults=\(defaultsData != nil) secrets=\(secretsPayload != nil)",
            since: applyStarted, thresholdMs: 50
        )
        AppLogger.sync(
            "full backup restored files=\(filesToInstall.count) defaults=\(defaultsData != nil) secrets=\(secretsPayload != nil)",
            level: .notice
        )
        return true
    }

    private static func installFile(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            let temporary = parent.appendingPathComponent(
                ".restore-\(UUID().uuidString).tmp", isDirectory: false
            )
            if fileManager.fileExists(atPath: temporary.path) {
                try fileManager.removeItem(at: temporary)
            }
            try fileManager.copyItem(at: source, to: temporary)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(
                    destination, withItemAt: temporary, backupItemName: nil, options: []
                )
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            AppLogger.error("Full backup: could not install a restored file", error: error,
                            context: ["destination": destination.lastPathComponent])
            throw error
        }
    }

    private static func discardUnusablePendingRestore(
        roots: FullBackupLocationRoots,
        pendingURL: URL,
        stagingId: UUID?
    ) {
        let fileManager = FileManager.default
        do {
            if fileManager.fileExists(atPath: pendingURL.path) {
                try fileManager.removeItem(at: pendingURL)
            }
        } catch {
            AppLogger.error("Full backup: unusable pending marker could not be removed", error: error)
        }
        if let stagingId {
            removeStaging(FullBackupRestoreStore.stagingDirectory(roots: roots, id: stagingId))
        }
    }

    private static func removeStaging(_ url: URL) {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            AppLogger.error("Full backup: staging cleanup failed", error: error)
        }
    }
}
