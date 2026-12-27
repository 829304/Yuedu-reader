import CryptoKit
import Foundation

/// Full-device backup, version 2.
///
/// One snapshot is a complete list of the app's selected data. Each file is stored once
/// under `/yuedu/full/v2/objects/<sha256>` and every snapshot points at those immutable
/// objects, so a second backup uploads only files whose bytes changed. A snapshot belongs
/// to the device that made it; restoring on another device copies it without overwriting
/// the old device's backup.
enum FullBackupConstants {
    static let schemaVersion = 1
    static let remoteRoot = "/yuedu/full/v2"
    static let objectsDirectory = remoteRoot + "/objects"
    static let devicesDirectory = remoteRoot + "/devices"
    /// Virtual path of the exported `UserDefaults` settings snapshot.
    static let defaultsPath = "generated/userdefaults.plist"
    /// Virtual path of the encrypted credentials blob (Keychain, login headers, cookies).
    static let secretsPath = "generated/secrets.enc"
    static let snapshotFileNamePrefix = "snapshot-"
}

enum FullBackupCoding {
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

struct FullBackupManifest: Codable, Equatable, Sendable {
    enum FileKind: String, Codable, Sendable {
        case file
        case defaultsPList
        case secrets
    }

    struct FileEntry: Codable, Equatable, Sendable {
        struct Chunk: Codable, Equatable, Sendable {
            var sha256: String
            var size: Int64
        }

        /// Virtual path: `documents/<rel>`, `support/<rel>`, `library/<rel>`,
        /// `caches/<rel>`, or `generated/userdefaults.plist`. Never an absolute path.
        var path: String
        var kind: FileKind
        var size: Int64
        /// Whole-file digest. For a chunked file this is not itself an object.
        var sha256: String
        /// Milliseconds since 1970. Nil for generated entries.
        var modifiedAtMillis: Int64?
        /// Present only for files above the chunking threshold; each chunk is an
        /// immutable object under the same object directory.
        var chunks: [Chunk]? = nil

        var isGeneratedDefaults: Bool { kind == .defaultsPList && path == FullBackupConstants.defaultsPath }
        var isGeneratedSecrets: Bool { kind == .secrets && path == FullBackupConstants.secretsPath }
    }

    var schemaVersion: Int
    var snapshotId: UUID
    var deviceId: String
    var deviceName: String
    var appVersion: String
    var appBuild: String
    var createdAt: Date
    var files: [FileEntry]
    var totalBytes: Int64
    /// SHA-256 of the plaintext secrets payload, when credentials are included.
    var secretsDigest: String? = nil
    /// SHA-256 of the PBKDF2-derived key, to tell whether the current passphrase
    /// still matches an earlier encrypted blob without downloading it.
    var secretsKeyVerifier: String? = nil
    var secretsSalt: Data? = nil
    var secretsIterations: Int? = nil
}

struct FullBackupDevicePointer: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var snapshotId: UUID
    var snapshotFile: String
}

struct FullBackupSnapshotSummary: Identifiable, Equatable, Sendable {
    var id: UUID { snapshotId }
    let snapshotId: UUID
    let deviceId: String
    let deviceName: String
    let appVersion: String
    let appBuild: String
    let createdAt: Date
    let totalBytes: Int64
    let fileCount: Int
    let includesSecrets: Bool
}

struct FullBackupPendingRestore: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var stagingId: UUID
    var manifest: FullBackupManifest
}

struct FullBackupSelection: Equatable, Sendable {
    var includePersonalFiles: Bool = true
    var includeDownloads: Bool = true

    static let all = FullBackupSelection()
}

struct FullBackupChunking: Equatable, Sendable {
    var thresholdBytes: Int64
    var chunkSizeBytes: Int64

    init(thresholdBytes: Int64 = 8 * 1_024 * 1_024, chunkSizeBytes: Int64 = 4 * 1_024 * 1_024) {
        self.thresholdBytes = max(0, thresholdBytes)
        self.chunkSizeBytes = max(1, chunkSizeBytes)
    }

    static let standard = FullBackupChunking()
}

enum FullBackupSchedule: String, CaseIterable, Identifiable, Sendable {
    case hourly
    case daily
    case weekly

    var id: String { rawValue }

    var interval: TimeInterval {
        switch self {
        case .hourly: return 60 * 60
        case .daily: return 24 * 60 * 60
        case .weekly: return 7 * 24 * 60 * 60
        }
    }

    var titleKey: String {
        switch self {
        case .hourly: return "每小時"
        case .daily: return "每天"
        case .weekly: return "每週"
        }
    }
}

enum FullBackupPreferences {
    static let includePersonalFilesKey = "full_backup_include_personal_files"
    static let includeDownloadsKey = "full_backup_include_downloads"
    static let wifiOnlyKey = "full_backup_wifi_only"
    static let autoBackupEnabledKey = "full_backup_auto_enabled"
    static let scheduleKey = "full_backup_schedule"
    static let chargingOnlyKey = "full_backup_charging_only"
    static let pendingKey = "full_backup_auto_pending"
    static let lastGarbageCollectionDateKey = "full_backup_last_gc_date"

    static func selection(from defaults: UserDefaults = .standard) -> FullBackupSelection {
        FullBackupSelection(
            includePersonalFiles: defaults.object(forKey: includePersonalFilesKey) as? Bool ?? true,
            includeDownloads: defaults.object(forKey: includeDownloadsKey) as? Bool ?? true
        )
    }

    static func wifiOnly(from defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: wifiOnlyKey) as? Bool ?? true
    }

    static func autoBackupEnabled(from defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: autoBackupEnabledKey) as? Bool ?? false
    }

    static func schedule(from defaults: UserDefaults = .standard) -> FullBackupSchedule {
        guard let raw = defaults.string(forKey: scheduleKey),
              let value = FullBackupSchedule(rawValue: raw) else { return .daily }
        return value
    }

    static func chargingOnly(from defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: chargingOnlyKey) as? Bool ?? false
    }
}

/// Device-local bookkeeping the backup engine persists across UI owners and launches.
/// `UserDefaults` is thread-safe but not marked `Sendable` by Foundation; the engine
/// confines all access to this wrapper.
struct FullBackupStateStore: @unchecked Sendable {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func lastGarbageCollectionDate() -> Date? {
        defaults.object(forKey: FullBackupPreferences.lastGarbageCollectionDateKey) as? Date
    }

    func recordGarbageCollection(at date: Date) {
        defaults.set(date, forKey: FullBackupPreferences.lastGarbageCollectionDateKey)
    }
}

struct FullBackupDeviceInfo: Equatable, Sendable {
    var deviceId: String
    var deviceName: String
    var appVersion: String
    var appBuild: String
}

struct FullBackupConnection: Equatable, Sendable {
    var serverUrl: String
    var username: String
    var password: String
}

struct FullBackupProgress: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case uploading(completed: Int, total: Int, name: String)
        case downloading(completedBytes: Int64, totalBytes: Int64)
    }

    var phase: Phase
}

enum FullBackupError: LocalizedError, Equatable {
    case notConfigured
    case invalidURL
    case unauthenticated
    case server(Int)
    case invalidResponse
    case manifestNotFound
    case unsupportedSchema(Int)
    case invalidManifest
    case missingObject
    case checksumMismatch
    case unsafePath
    case restoreAlreadyPending
    case manifestChanged
    case wifiRequired
    case insufficientStorage
    case operationInProgress
    case passphraseRequired
    case wrongBackupPassphrase
    case secretsFailed

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return localized("請先完成 WebDAV 伺服器設定")
        case .invalidURL:
            return localized("伺服器網址格式無效")
        case .unauthenticated:
            return localized("認證失敗，請確認帳號和密碼")
        case .server(let code):
            return String(format: localized("連線失敗（HTTP %d）"), code)
        case .invalidResponse:
            return localized("伺服器未返回資料")
        case .manifestNotFound:
            return localized("找不到備份資訊清單")
        case .unsupportedSchema:
            return localized("備份版本過新，請先更新 App")
        case .invalidManifest:
            return localized("備份資訊清單無效")
        case .missingObject:
            return localized("備份檔案不完整")
        case .checksumMismatch:
            return localized("備份檔案校驗失敗")
        case .unsafePath:
            return localized("備份包含不安全的檔案路徑")
        case .restoreAlreadyPending:
            return localized("已有備份等待重新開啟 App 完成恢復")
        case .manifestChanged:
            return localized("備份已在伺服器更新，請重新整理清單")
        case .wifiRequired:
            return localized("請連接 Wi-Fi 後再試，或關閉「僅在 Wi-Fi 下備份與恢復」")
        case .insufficientStorage:
            return localized("裝置可用空間不足，無法下載這份備份")
        case .operationInProgress:
            return localized("已有備份操作正在進行，請稍後再試")
        case .passphraseRequired:
            return localized("請先在上方設定備份密碼")
        case .wrongBackupPassphrase:
            return localized("備份密碼不正確")
        case .secretsFailed:
            return localized("備份憑證資料處理失敗")
        }
    }
}

enum FullBackupDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            do { try handle.close() } catch {
                AppLogger.error("Full backup: file handle close failed", error: error)
            }
        }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_024 * 1_024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Whole-file digest plus fixed-size chunks when the file is above the threshold.
    static func digest(
        fileAt url: URL,
        chunking: FullBackupChunking
    ) throws -> (sha256: String, chunks: [FullBackupManifest.FileEntry.Chunk]?) {
        let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let size = Int64(fileSize)
        guard size > chunking.thresholdBytes else {
            return (try sha256Hex(fileAt: url), nil)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            do { try handle.close() } catch {
                AppLogger.error("Full backup: file handle close failed", error: error)
            }
        }
        let chunkCapacity = Int(chunking.chunkSizeBytes)
        var fullHasher = SHA256()
        var chunks: [FullBackupManifest.FileEntry.Chunk] = []
        while true {
            var chunk = Data()
            chunk.reserveCapacity(min(chunkCapacity, 1_024 * 1_024))
            while chunk.count < chunkCapacity {
                let piece = try handle.read(upToCount: min(1_024 * 1_024, chunkCapacity - chunk.count)) ?? Data()
                if piece.isEmpty { break }
                chunk.append(piece)
            }
            if chunk.isEmpty { break }
            fullHasher.update(data: chunk)
            chunks.append(.init(
                sha256: SHA256.hash(data: chunk).map { String(format: "%02x", $0) }.joined(),
                size: Int64(chunk.count)
            ))
        }
        return (fullHasher.finalize().map { String(format: "%02x", $0) }.joined(), chunks)
    }

    static func fileSize(at url: URL) throws -> Int64 {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return Int64(size)
    }

    static func readChunk(from url: URL, offset: Int64, size: Int64) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            do { try handle.close() } catch {
                AppLogger.error("Full backup: chunk file close failed", error: error)
            }
        }
        try handle.seek(toOffset: UInt64(offset))
        var data = Data()
        data.reserveCapacity(Int(size))
        while Int64(data.count) < size {
            let piece = try handle.read(upToCount: Int(size - Int64(data.count))) ?? Data()
            if piece.isEmpty { break }
            data.append(piece)
        }
        guard Int64(data.count) == size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }
}
