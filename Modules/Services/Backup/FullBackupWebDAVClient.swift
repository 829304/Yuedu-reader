import Foundation

/// Transport for the full-device backup (v2).
///
/// Keeps the system's certificate validation: a full backup carries the library, notes and
/// settings, so a certificate the system rejects is not accepted just because a source
/// browser would proceed. Large files are uploaded and downloaded from file URLs, never held
/// in `Data`.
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

    /// Creates `path` and any missing parents. Existing collections (405) return at once;
    /// a missing parent (409) is created recursively and then the child is retried, so an
    /// already-existing tree costs one request instead of one per path component.
    func ensureDirectories(_ path: String) async throws {
        try await ensureDirectory(path)
    }

    private func ensureDirectory(_ path: String) async throws {
        let request = try makeRequest(path: path, method: "MKCOL")
        let (_, response) = try await retrying { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse else { throw FullBackupError.invalidResponse }
        switch http.statusCode {
        case 200, 201, 204, 405:
            return
        case 401:
            throw FullBackupError.unauthenticated
        case 409:
            guard let parent = Self.parentPath(of: path) else {
                AppLogger.sync("full backup MKCOL \(path) → 409", level: .error)
                throw FullBackupError.server(409)
            }
            try await ensureDirectory(parent)
            try await ensureDirectory(path)
        default:
            AppLogger.sync("full backup MKCOL \(path) → \(http.statusCode)", level: .error)
            throw FullBackupError.server(http.statusCode)
        }
    }

    private static func parentPath(of path: String) -> String? {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/"), slash != trimmed.startIndex else { return nil }
        return String(trimmed[..<slash])
    }

    func putData(_ data: Data, path: String) async throws {
        var request = try makeRequest(path: path, method: "PUT")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let response = try await upload(.data(data), request: request, path: path)
        try checkUploadResponse(response, path: path, bytes: data.count)
    }

    func putFile(at fileURL: URL, path: String) async throws {
        var request = try makeRequest(path: path, method: "PUT")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let response = try await upload(.file(fileURL), request: request, path: path)
        try checkUploadResponse(response, path: path, bytes: nil)
    }

    private enum UploadPayload {
        case data(Data)
        case file(URL)
    }

    private static let maxRateLimitRetries = 3
    private static let baseRateLimitDelayMilliseconds = 500

    /// Uploads one request, retrying a rate-limited response (429/503) up to three times
    /// with `Retry-After` when present, otherwise 500/1000/2000 ms.
    private func upload(
        _ payload: UploadPayload,
        request: URLRequest,
        path: String
    ) async throws -> URLResponse {
        var attempt = 0
        while true {
            let response = try await retrying {
                switch payload {
                case .data(let data):
                    return try await session.upload(for: request, from: data).1
                case .file(let fileURL):
                    return try await session.upload(for: request, fromFile: fileURL).1
                }
            }
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 429 || http.statusCode == 503,
                  attempt < Self.maxRateLimitRetries else {
                return response
            }
            attempt += 1
            let delay = Self.rateLimitDelayMilliseconds(response: http, attempt: attempt)
            AppLogger.sync(
                "full backup PUT \(path) → \(http.statusCode); retry \(attempt)/\(Self.maxRateLimitRetries) in \(delay)ms",
                level: .warning
            )
            try await ContinuousClock().sleep(for: .milliseconds(Int64(delay)))
        }
    }

    private static func rateLimitDelayMilliseconds(
        response: HTTPURLResponse,
        attempt: Int
    ) -> Int {
        if let header = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = TimeInterval(header.trimmingCharacters(in: .whitespaces)),
           seconds >= 0 {
            return min(10_000, Int(seconds * 1_000))
        }
        return min(4_000, baseRateLimitDelayMilliseconds * (1 << (attempt - 1)))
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
