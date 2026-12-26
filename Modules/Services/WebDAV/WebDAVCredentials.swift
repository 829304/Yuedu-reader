import Foundation
import Security

/// Where the WebDAV backup password lives.
///
/// Earlier builds kept it in `UserDefaults` under `webdav_password`. It is now a
/// Keychain item in its own service, so it is still available after the first unlock
/// for background sync and never travels in preferences or a backup snapshot. The old
/// defaults key is migrated on first read and removed once the Keychain write works.
enum WebDAVCredentials {
    /// Separate service: clearing book-source logins or AI keys never clears this.
    static let service = "com.yuedu.webdavBackup"
    static let passwordAccount = "webdav_password"
    static let legacyDefaultsKey = "webdav_password"

    /// Reads the saved password, migrating a legacy UserDefaults value once.
    static func loadPassword(defaults: UserDefaults = .standard) -> String {
        if let stored = KeychainHelper.load(
            account: passwordAccount,
            service: service,
            accessibility: kSecAttrAccessibleAfterFirstUnlock
        ) {
            return stored
        }
        guard let legacy = defaults.string(forKey: legacyDefaultsKey), !legacy.isEmpty else {
            return ""
        }
        let saved = KeychainHelper.save(
            account: passwordAccount,
            data: legacy,
            service: service,
            accessibility: kSecAttrAccessibleAfterFirstUnlock
        )
        if saved {
            defaults.removeObject(forKey: legacyDefaultsKey)
        }
        return legacy
    }

    /// The password a legacy WebDAV library migration should copy. Unlike `loadPassword`,
    /// this does not remove the old defaults entry yet; the settings store migrates it.
    static func migrationPassword(defaults: UserDefaults) -> String? {
        if let stored = KeychainHelper.load(
            account: passwordAccount,
            service: service,
            accessibility: kSecAttrAccessibleAfterFirstUnlock
        ), !stored.isEmpty {
            return stored
        }
        guard let legacy = defaults.string(forKey: legacyDefaultsKey), !legacy.isEmpty else {
            return nil
        }
        return legacy
    }

    /// Saves the password in Keychain. Empty clears it.
    static func savePassword(_ password: String, defaults: UserDefaults = .standard) {
        guard !password.isEmpty else {
            KeychainHelper.delete(account: passwordAccount, service: service)
            if defaults.string(forKey: legacyDefaultsKey) != nil {
                defaults.removeObject(forKey: legacyDefaultsKey)
            }
            return
        }
        let saved = KeychainHelper.save(
            account: passwordAccount,
            data: password,
            service: service,
            accessibility: kSecAttrAccessibleAfterFirstUnlock
        )
        if saved, defaults.string(forKey: legacyDefaultsKey) != nil {
            defaults.removeObject(forKey: legacyDefaultsKey)
        }
    }
}
