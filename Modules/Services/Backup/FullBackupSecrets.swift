import CommonCrypto
import CryptoKit
import Foundation
import Security

/// AES-GCM encryption for the backup's credentials blob.
///
/// The key is derived from the reader's backup passphrase with PBKDF2-HMAC-SHA256
/// using a random per-blob salt. A separate verifier (SHA-256 of the derived key)
/// lets a later backup tell whether the stored passphrase still matches the previous
/// encrypted blob without downloading and decrypting it.
enum FullBackupSecretCipher {
    static let defaultIterations = 210_000
    static let saltLength = 16

    struct KeyMaterial: Sendable {
        let salt: Data
        let iterations: Int
        let verifier: String
        let key: SymmetricKey
    }

    private struct Blob: Codable {
        var version: Int
        var kdf: String
        var iterations: Int
        var salt: Data
        var sealed: Data
    }

    static func makeKeyMaterial(
        passphrase: String,
        salt: Data? = nil,
        iterations: Int = defaultIterations
    ) throws -> KeyMaterial {
        guard !passphrase.isEmpty, iterations > 0 else {
            throw FullBackupError.passphraseRequired
        }
        let actualSalt: Data
        if let salt {
            actualSalt = salt
        } else {
            var bytes = [UInt8](repeating: 0, count: saltLength)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            guard status == errSecSuccess else {
                AppLogger.error("Full backup: salt generation failed", context: ["status": status])
                throw FullBackupError.secretsFailed
            }
            actualSalt = Data(bytes)
        }
        let derived = try deriveKeyBytes(
            passphrase: passphrase, salt: actualSalt, iterations: iterations
        )
        return KeyMaterial(
            salt: actualSalt,
            iterations: iterations,
            verifier: FullBackupDigest.sha256Hex(derived),
            key: SymmetricKey(data: derived)
        )
    }

    static func encrypt(_ plaintext: Data, keyMaterial: KeyMaterial) throws -> Data {
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(plaintext, using: keyMaterial.key)
        } catch {
            AppLogger.error("Full backup: secrets encryption failed", error: error)
            throw FullBackupError.secretsFailed
        }
        guard let combined = sealed.combined else {
            throw FullBackupError.secretsFailed
        }
        let blob = Blob(
            version: 1,
            kdf: "pbkdf2-hmac-sha256",
            iterations: keyMaterial.iterations,
            salt: keyMaterial.salt,
            sealed: combined
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(blob)
        } catch {
            AppLogger.error("Full backup: secrets blob encoding failed", error: error)
            throw FullBackupError.secretsFailed
        }
    }

    static func decrypt(_ data: Data, passphrase: String) throws -> Data {
        guard !passphrase.isEmpty else { throw FullBackupError.passphraseRequired }
        let blob: Blob
        do {
            blob = try JSONDecoder().decode(Blob.self, from: data)
        } catch {
            AppLogger.error("Full backup: secrets blob could not be decoded", error: error)
            throw FullBackupError.invalidManifest
        }
        guard blob.version == 1, blob.kdf == "pbkdf2-hmac-sha256",
              blob.iterations > 0, !blob.salt.isEmpty, !blob.sealed.isEmpty else {
            throw FullBackupError.invalidManifest
        }
        let derived: Data
        do {
            derived = try deriveKeyBytes(
                passphrase: passphrase, salt: blob.salt, iterations: blob.iterations
            )
        } catch {
            throw FullBackupError.secretsFailed
        }
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(combined: blob.sealed)
        } catch {
            AppLogger.error("Full backup: secrets ciphertext malformed", error: error)
            throw FullBackupError.invalidManifest
        }
        do {
            return try AES.GCM.open(box, using: SymmetricKey(data: derived))
        } catch {
            throw FullBackupError.wrongBackupPassphrase
        }
    }

    static func matches(
        passphrase: String,
        salt: Data,
        iterations: Int,
        verifier: String
    ) -> Bool {
        guard !passphrase.isEmpty, iterations > 0, !salt.isEmpty else { return false }
        do {
            let derived = try deriveKeyBytes(
                passphrase: passphrase, salt: salt, iterations: iterations
            )
            return FullBackupDigest.sha256Hex(derived) == verifier
        } catch {
            AppLogger.error("Full backup: passphrase verification failed", error: error)
            return false
        }
    }

    private static func deriveKeyBytes(
        passphrase: String,
        salt: Data,
        iterations: Int
    ) throws -> Data {
        let keyLength = 32
        var derived = Data(count: keyLength)
        let status = derived.withUnsafeMutableBytes { output in
            salt.withUnsafeBytes { saltBytes in
                passphrase.withCString { password in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        password,
                        strlen(password),
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        output.bindMemory(to: UInt8.self).baseAddress,
                        keyLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            AppLogger.error("Full backup: PBKDF2 failed", context: ["status": status])
            throw FullBackupError.secretsFailed
        }
        return derived
    }
}

/// The backup passphrase stored on this device so automatic backups can encrypt the
/// credentials blob without asking again. Excluded from the snapshot itself.
enum FullBackupSecretStore {
    static let service = "com.yuedu.fullBackupCredentials"
    static let account = "backup_passphrase"

    static func loadPassphrase() -> String? {
        guard let value = KeychainHelper.load(
            account: account,
            service: service,
            accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ), !value.isEmpty else { return nil }
        return value
    }

    @discardableResult
    static func savePassphrase(_ passphrase: String) -> Bool {
        guard !passphrase.isEmpty else { return clearPassphrase() }
        return KeychainHelper.save(
            account: account,
            data: passphrase,
            service: service,
            accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
    }

    @discardableResult
    static func clearPassphrase() -> Bool {
        KeychainHelper.delete(account: account, service: service)
    }
}

struct FullBackupSecretsPayload: Codable, Equatable, Sendable {
    struct KeychainItem: Codable, Equatable, Sendable {
        var service: String
        var account: String
        var value: String
    }

    var version: Int = 1
    var keychain: [KeychainItem]
    /// Persistent domain of `com.yuedu.loginStore` (login headers per source).
    var loginStore: Data?
    /// Contents of `Library/legado_cookies.json`.
    var cookieStore: Data?
}

enum FullBackupSecrets {
    static let loginStoreSuiteName = "com.yuedu.loginStore"

    static let knownKeychainServices: [String] = [
        KeychainHelper.loginService,
        KeychainHelper.aiService,
        WebDAVCredentials.service,
    ]

    static func collectPlaintext(roots: FullBackupLocationRoots) throws -> Data {
        var keychain: [FullBackupSecretsPayload.KeychainItem] = []
        for service in knownKeychainServices {
            let items = try keychainItems(for: service)
            keychain.append(contentsOf: items)
        }
        keychain.sort {
            if $0.service != $1.service { return $0.service < $1.service }
            return $0.account < $1.account
        }

        var loginStore: Data?
        if let suite = UserDefaults(suiteName: loginStoreSuiteName),
           let domain = suite.persistentDomain(forName: loginStoreSuiteName),
           !domain.isEmpty {
            do {
                loginStore = try PropertyListSerialization.data(
                    fromPropertyList: domain, format: .xml, options: 0
                )
            } catch {
                AppLogger.error("Full backup: login store export failed", error: error)
                throw FullBackupError.secretsFailed
            }
        }

        var cookieStore: Data?
        let cookieURL = roots.library.appendingPathComponent("legado_cookies.json")
        if FileManager.default.fileExists(atPath: cookieURL.path) {
            do {
                cookieStore = try Data(contentsOf: cookieURL)
            } catch {
                AppLogger.error("Full backup: cookie store read failed", error: error)
                throw FullBackupError.secretsFailed
            }
        }

        let payload = FullBackupSecretsPayload(
            keychain: keychain, loginStore: loginStore, cookieStore: cookieStore
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(payload)
        } catch {
            AppLogger.error("Full backup: secrets payload encoding failed", error: error)
            throw FullBackupError.secretsFailed
        }
    }

    static func decodePlaintext(_ data: Data) throws -> FullBackupSecretsPayload {
        let payload: FullBackupSecretsPayload
        do {
            payload = try JSONDecoder().decode(FullBackupSecretsPayload.self, from: data)
        } catch {
            AppLogger.error("Full backup: decrypted secrets payload could not be decoded", error: error)
            throw FullBackupError.invalidManifest
        }
        try validate(payload)
        return payload
    }

    static func validate(_ payload: FullBackupSecretsPayload) throws {
        guard payload.version == 1 else { throw FullBackupError.invalidManifest }
        let known = Set(knownKeychainServices)
        for item in payload.keychain {
            guard known.contains(item.service), !item.account.isEmpty else {
                throw FullBackupError.invalidManifest
            }
        }
        if let loginStore = payload.loginStore {
            do {
                let object = try PropertyListSerialization.propertyList(
                    from: loginStore, options: [], format: nil
                )
                guard object is [String: Any] else { throw FullBackupError.invalidManifest }
            } catch let error as FullBackupError {
                throw error
            } catch {
                AppLogger.error("Full backup: login store payload invalid", error: error)
                throw FullBackupError.invalidManifest
            }
        }
    }

    static func apply(
        _ payload: FullBackupSecretsPayload,
        roots: FullBackupLocationRoots
    ) throws {
        try validate(payload)

        for service in knownKeychainServices {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
            ]
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                AppLogger.error("Full backup: keychain clear failed", context: ["status": status])
                throw FullBackupError.secretsFailed
            }
        }
        for item in payload.keychain {
            guard KeychainHelper.save(
                account: item.account,
                data: item.value,
                service: item.service,
                accessibility: kSecAttrAccessibleAfterFirstUnlock
            ) else {
                throw FullBackupError.secretsFailed
            }
        }

        if let suite = UserDefaults(suiteName: loginStoreSuiteName) {
            if let existing = suite.persistentDomain(forName: loginStoreSuiteName) {
                for key in existing.keys { suite.removeObject(forKey: key) }
            }
            if let loginStore = payload.loginStore {
                let object = try PropertyListSerialization.propertyList(
                    from: loginStore, options: [], format: nil
                )
                guard let values = object as? [String: Any] else {
                    throw FullBackupError.invalidManifest
                }
                for (key, value) in values { suite.set(value, forKey: key) }
            }
        }

        let cookieURL = roots.library.appendingPathComponent("legado_cookies.json")
        do {
            if let cookieStore = payload.cookieStore {
                try FileManager.default.createDirectory(
                    at: roots.library, withIntermediateDirectories: true
                )
                try cookieStore.write(to: cookieURL, options: .atomic)
            } else if FileManager.default.fileExists(atPath: cookieURL.path) {
                try FileManager.default.removeItem(at: cookieURL)
            }
        } catch {
            AppLogger.error("Full backup: cookie store restore failed", error: error)
            throw FullBackupError.secretsFailed
        }
        AppLogger.sync(
            "full backup restored secrets keychain=\(payload.keychain.count) loginStore=\(payload.loginStore != nil) cookies=\(payload.cookieStore != nil)",
            level: .notice
        )
    }

    private static func keychainItems(
        for service: String
    ) throws -> [FullBackupSecretsPayload.KeychainItem] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else {
            AppLogger.error("Full backup: keychain query failed", context: [
                "service": service, "status": status,
            ])
            throw FullBackupError.secretsFailed
        }
        let dictionaries: [[String: Any]]
        if let array = result as? [[String: Any]] {
            dictionaries = array
        } else if let single = result as? [String: Any] {
            dictionaries = [single]
        } else {
            dictionaries = []
        }
        var items: [FullBackupSecretsPayload.KeychainItem] = []
        for dictionary in dictionaries {
            guard let account = dictionary[kSecAttrAccount as String] as? String,
                  let data = dictionary[kSecValueData as String] as? Data,
                  let value = String(data: data, encoding: .utf8) else { continue }
            items.append(.init(service: service, account: account, value: value))
        }
        return items
    }
}
