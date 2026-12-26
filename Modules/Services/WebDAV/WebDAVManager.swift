import Combine
import Foundation

/// The WebDAV server settings shared by full-device backup and local backup settings.
/// The legacy `/yuedu/*.json` WebDAV sync has been removed; full backup keeps its own
/// snapshot format under `/yuedu/full/v2/`.
@MainActor
final class WebDAVManager: @MainActor ObservableObject {

    static let shared = WebDAVManager()

    // MARK: Settings (persisted to UserDefaults)

    @Published var serverUrl: String {
        didSet { UserDefaults.standard.set(serverUrl, forKey: "webdav_url") }
    }
    @Published var username: String {
        didSet { UserDefaults.standard.set(username, forKey: "webdav_username") }
    }
    @Published var password: String {
        didSet { WebDAVCredentials.savePassword(password) }
    }

    // MARK: Initialization

    private init() {
        serverUrl = UserDefaults.standard.string(forKey: "webdav_url") ?? ""
        username = UserDefaults.standard.string(forKey: "webdav_username") ?? ""
        password = WebDAVCredentials.loadPassword()
    }
}
