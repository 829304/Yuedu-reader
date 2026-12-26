import Foundation

/// Transport for the full-device backup (v2).
///
/// Unlike `WebDAVManager`'s legacy session, this one keeps the system's certificate
/// validation: a full backup carries the library, notes and settings, so a certificate
/// the system rejects is not accepted just because a source browser would proceed.
/// Large files are uploaded and downloaded from file URLs, never held in `Data`.
actor FullBackupWebDAVClient {
    private let baseURL: String
    private let authorization: String
    private let session: URLSession

    init(connection: FullBackupConnection) throws {
        let trimmed = connection.serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FullBackupError.notConfigured }
        let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let url = URL(string: base), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else {
            throw FullBackupError.invalidURL
        }
        baseURL = base
        let credentials = "\(connection.username):\(connection.password)"
        authorization = "Basic " + Data(credentials.utf8).base64EncodedString()

        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3_600
        configuration.httpShouldUsePipelining = false
        session = URLSession(configuration: configuration)
    }

    // MARK: - Directory listing

    /// `PROPFIND Depth: 1` on a collection. A missing collection is empty.
    func list(path: String) async throws -> [WebDAVBrowseClient.Entry] {
        let collectionURL = try resolvedURL(path: path)
        var request = try makeRequest(path: path, method: "PROPFIND")
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.propfindBody.utf8)

        let (data, response) = try await retrying { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse else { throw FullBackupError.invalidResponse }
        if http.statusCode == 404 { return [] }
        if http.statusCode == 401 { throw FullBackupError.unauthenticated }
        guard http.statusCode == 207 || http.statusCode == 200 else {
            throw FullBackupError.server(http.statusCode)
        }
        do {
            return try WebDAVBrowseClient.parseListing(
                data: data, collectionURL: http.url ?? collectionURL
            )
        } catch {
            AppLogger.error("Full backup: PROPFIND response could not be read", error: error,
                            context: ["path": path])
            throw FullBackupError.invalidResponse
        }
    }

    // MARK: - Writing

    /// Creates every collection along `path`, accepting an already-existing one (405).
    func ensureDirectories(_ path: String) async throws {
        let components = path.split(separator: "/").map(String.init)
        var partial = ""
        for component in components {
            partial += "/" + component
            let request = try makeRequest(path: partial, method: "MKCOL")
            let (_, response) = try await retrying { try await session.data(for: request) }
            guard let http = response as? HTTPURLResponse else { throw FullBackupError.invalidResponse }
            switch http.statusCode {
            case 200, 201, 204, 405:
                continue
            case 401:
                throw FullBackupError.unauthenticated
            default:
                AppLogger.sync("full backup MKCOL \(partial) → \(http.statusCode)", level: .error)
                throw FullBackupError.server(http.statusCode)
            }
        }
    }

    func putData(_ data: Data, path: String) async throws {
        var request = try makeRequest(path: path, method: "PUT")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await retrying {
            try await session.upload(for: request, from: data)
        }
        try checkUploadResponse(response, path: path, bytes: data.count)
    }

    func putFile(at fileURL: URL, path: String) async throws {
        var request = try makeRequest(path: path, method: "PUT")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await retrying {
            try await session.upload(for: request, fromFile: fileURL)
        }
        try checkUploadResponse(response, path: path, bytes: nil)
    }

    private func checkUploadResponse(_ response: URLResponse, path: String, bytes: Int?) throws {
        guard let http = response as? HTTPURLResponse else { throw FullBackupError.invalidResponse }
        if let bytes {
            AppLogger.sync("full backup PUT \(path) \(bytes)B → \(http.statusCode)", level: .notice)
        } else {
            AppLogger.sync("full backup PUT \(path) file → \(http.statusCode)", level: .notice)
        }
        if http.statusCode == 401 { throw FullBackupError.unauthenticated }
        guard (200...299).contains(http.statusCode) else {
            throw FullBackupError.server(http.statusCode)
        }
    }

    /// Deletes a remote file. A missing file (404) is already the desired state.
    func delete(path: String) async throws {
        let request = try makeRequest(path: path, method: "DELETE")
        let (_, response) = try await retrying { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse else { throw FullBackupError.invalidResponse }
        if http.statusCode == 404 { return }
        if http.statusCode == 401 { throw FullBackupError.unauthenticated }
        guard (200...299).contains(http.statusCode) else {
            throw FullBackupError.server(http.statusCode)
        }
        AppLogger.sync("full backup DELETE \(path) → \(http.statusCode)", level: .notice)
    }

    // MARK: - Reading

    /// Returns nil for a 404; other failures throw.
    func getData(path: String) async throws -> Data? {
        let request = try makeRequest(path: path, method: "GET")
        let (data, response) = try await retrying { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse else { throw FullBackupError.invalidResponse }
        if http.statusCode == 404 { return nil }
        if http.statusCode == 401 { throw FullBackupError.unauthenticated }
        AppLogger.sync("full backup GET \(path) → \(http.statusCode) \(data.count)B", level: .notice)
        guard (200...299).contains(http.statusCode) else {
            throw FullBackupError.server(http.statusCode)
        }
        return data
    }

    /// Downloads to `destination`. Returns false when the server has no such file.
    @discardableResult
    func downloadFile(path: String, to destination: URL) async throws -> Bool {
        let request = try makeRequest(path: path, method: "GET")
        let (temporaryURL, response) = try await retrying {
            try await session.download(for: request)
        }
        guard let http = response as? HTTPURLResponse else { throw FullBackupError.invalidResponse }
        if http.statusCode == 404 { return false }
        if http.statusCode == 401 { throw FullBackupError.unauthenticated }
        guard (200...299).contains(http.statusCode) else {
            throw FullBackupError.server(http.statusCode)
        }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: temporaryURL, to: destination)
        } catch {
            AppLogger.error("Full backup: downloaded file could not be moved", error: error,
                            context: ["path": path])
            throw error
        }
        return true
    }

    // MARK: - Request helpers

    private func resolvedURL(path: String) throws -> URL {
        let suffix = path.hasPrefix("/") ? path : "/" + path
        guard let url = URL(string: baseURL + suffix) else { throw FullBackupError.invalidURL }
        return url
    }

    private func makeRequest(path: String, method: String) throws -> URLRequest {
        var request = URLRequest(url: try resolvedURL(path: path))
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    private func retrying<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            guard Self.isTransientConnectionError(error) else { throw error }
            AppLogger.sync("full backup retry after transient connection error", level: .notice)
            return try await operation()
        }
    }

    private nonisolated static func isTransientConnectionError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return urlError.code == .networkConnectionLost || urlError.code == .timedOut
    }

    private static let propfindBody = """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:resourcetype/><d:getcontentlength/><d:getetag/><d:getlastmodified/></d:prop></d:propfind>
    """
}
