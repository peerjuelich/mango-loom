import Foundation

// MARK: - Wire types (see share-server/src/index.js)

struct ShareServerConfig: Codable, Sendable, Equatable {
    let maxUploadBytes: Int64
    let partSizeBytes: Int64
    let linkTtlDays: Double
    let maxVideosPerUploader: Int
    let maxStorageBytesPerUploader: Int64
    let registration: String          // "open" | "code" | "closed"
    let visibility: String
    let retention: String
    let privateLinks: Bool?
}

struct RemoteVideo: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let clientRef: String
    let url: String
    let title: String
    let status: String                // uploading | ready | revoked | expired | abandoned | rejected
    let sizeBytes: Int64
    let durationSeconds: Double?
    let partSizeBytes: Int64
    let partCount: Int
    let createdAt: String
    let readyAt: String?
    let expiresAt: String
    let deletedAt: String?
    let receivedParts: [Int]?
    let passwordProtected: Bool?
    let ttlSeconds: Int?

    var expiresDate: Date? { ISO8601DateFormatter.withFraction.date(from: expiresAt) }
    var createdDate: Date? { ISO8601DateFormatter.withFraction.date(from: createdAt) }
    var watchURL: URL? {
        guard passwordProtected == true, status == "ready", let expiresDate, expiresDate > Date() else { return nil }
        return ShareServerAddress.watchURL(url)
    }
    var isLive: Bool { status == "ready" || status == "uploading" }
}

extension ISO8601DateFormatter {
    nonisolated(unsafe) static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

enum ShareError: LocalizedError, Equatable {
    case notConfigured
    case invalidAccess, outdatedServer
    case insecureServer
    case server(status: Int, code: String, message: String)
    case network(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidAccess: return "Choose a password of at least 12 characters and a valid expiry."
        case .outdatedServer: return "This server doesn't support private links. Update the server before sharing."
        case .notConfigured:
            return "Sharing isn't set up. Add a share server in Settings ▸ Sharing — your recordings stay on this Mac until you do."
        case .insecureServer:
            return "The share server address must start with https:// (plain http is only allowed for a server on this Mac)."
        case .server(_, _, let message):
            return message
        case .network(let why):
            return "Couldn't reach the share server (\(why)). Your recording is safe on this Mac — try again when you're back online."
        case .invalidResponse:
            return "The share server sent an unexpected answer. Check the server address in Settings ▸ Sharing."
        }
    }

    /// Worth retrying automatically (same request, a moment later).
    var isTransient: Bool {
        switch self {
        case .network: return true
        case .server(let status, let code, _):
            return status >= 500 && code != "server_full" && code != "quota_exceeded" && code != "misconfigured"
                || status == 408 || code == "part_failed"
        default: return false
        }
    }

    var code: String? { if case .server(_, let c, _) = self { return c }; return nil }
    var status: Int? { if case .server(let s, _, _) = self { return s }; return nil }
}

// MARK: - API

protocol ShareAPI: Sendable {
    func config() async throws -> ShareServerConfig
    func register(code: String?) async throws -> String
    func createVideo(token: String, clientRef: String, title: String, sizeBytes: Int64,
                     durationSeconds: Double?, restart: Bool, proof: String, ttlSeconds: Int) async throws -> RemoteVideo
    func uploadPart(token: String, videoID: String, partNumber: Int, data: Data,
                    progress: @escaping @Sendable (Int64) -> Void) async throws
    func complete(token: String, videoID: String) async throws -> RemoteVideo
    func list(token: String) async throws -> [RemoteVideo]
    func revoke(token: String, videoID: String) async throws -> RemoteVideo
}

/// The real HTTP client. Credentials (the upload token) only ever go to the
/// configured server, in the Authorization header.
struct HTTPShareAPI: ShareAPI {
    let base: URL
    var session: URLSession = .shared

    func config() async throws -> ShareServerConfig {
        try await json(request("GET", "/api/config"))
    }

    func register(code: String?) async throws -> String {
        struct R: Decodable { let token: String }
        var body: [String: Any] = [:]
        if let code, !code.isEmpty { body["code"] = code }
        let r: R = try await json(request("POST", "/api/register", json: body))
        return r.token
    }

    func createVideo(token: String, clientRef: String, title: String, sizeBytes: Int64,
                     durationSeconds: Double?, restart: Bool, proof: String, ttlSeconds: Int) async throws -> RemoteVideo {
        var body: [String: Any] = ["clientRef": clientRef, "title": title, "sizeBytes": sizeBytes,
                                   "contentType": "video/mp4", "restart": restart,
                                   "proof": proof, "ttlSeconds": ttlSeconds]
        if let durationSeconds { body["durationSeconds"] = durationSeconds }
        return try checkedVideo(await json(request("POST", "/api/videos", token: token, json: body)))
    }

    func uploadPart(token: String, videoID: String, partNumber: Int, data: Data,
                    progress: @escaping @Sendable (Int64) -> Void) async throws {
        var req = request("PUT", "/api/videos/\(videoID)/parts/\(partNumber)", token: token)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120
        let delegate = UploadProgressDelegate(progress)
        let (respData, resp): (Data, URLResponse)
        do {
            (respData, resp) = try await session.upload(for: req, from: data, delegate: delegate)
        } catch {
            throw Self.networkError(error)
        }
        try Self.check(resp, respData)
    }

    func complete(token: String, videoID: String) async throws -> RemoteVideo {
        try checkedVideo(await json(request("POST", "/api/videos/\(videoID)/complete", token: token, json: [:])))
    }

    func list(token: String) async throws -> [RemoteVideo] {
        struct R: Decodable { let videos: [RemoteVideo] }
        let r: R = try await json(request("GET", "/api/videos", token: token))
        return try r.videos.map(checkedVideo)
    }

    private func checkedVideo(_ video: RemoteVideo) throws -> RemoteVideo {
        guard let url = ShareServerAddress.watchURL(video.url),
              ShareServerAddress.origin(of: url) == ShareServerAddress.origin(of: base),
              url.query == nil, url.fragment == nil,
              url.path.range(of: #"^/v/[A-Za-z0-9_-]{16,64}$"#, options: .regularExpression) != nil
        else { throw ShareError.invalidResponse }
        if video.status == "ready", video.passwordProtected == true {
            guard let ready = video.readyAt.flatMap({ ISO8601DateFormatter.withFraction.date(from: $0) }),
                  let expires = video.expiresDate, let ttl = video.ttlSeconds, ttl > 0, expires > ready,
                  expires.timeIntervalSince(ready) <= Double(ttl) + 0.01
            else { throw ShareError.invalidResponse }
        }
        return video
    }

    func revoke(token: String, videoID: String) async throws -> RemoteVideo {
        try await json(request("DELETE", "/api/videos/\(videoID)", token: token))
    }

    // MARK: plumbing

    private func request(_ method: String, _ path: String, token: String? = nil, json: [String: Any]? = nil) -> URLRequest {
        var req = URLRequest(url: base.appendingPathComponent(String(path.dropFirst())))
        req.httpMethod = method
        req.timeoutInterval = 30
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: json)
        }
        return req
    }

    private func json<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: req, delegate: NoRedirect())
        } catch {
            throw Self.networkError(error)
        }
        try Self.check(resp, data)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ShareError.invalidResponse
        }
    }

    static func check(_ resp: URLResponse, _ data: Data) throws {
        guard let http = resp as? HTTPURLResponse else { throw ShareError.invalidResponse }
        guard (200 ..< 300).contains(http.statusCode) else {
            struct E: Decodable { let error: String?; let message: String? }
            let e = try? JSONDecoder().decode(E.self, from: data)
            throw ShareError.server(status: http.statusCode, code: e?.error ?? "http_\(http.statusCode)",
                                    message: e?.message ?? "The share server answered \(http.statusCode).")
        }
    }

    static func networkError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return CancellationError() }
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorAppTransportSecurityRequiresSecureConnection {
            return ShareError.insecureServer
        }
        return ShareError.network(ns.localizedDescription)
    }
}

private class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class UploadProgressDelegate: NoRedirect, @unchecked Sendable {
    let onProgress: @Sendable (Int64) -> Void
    init(_ p: @escaping @Sendable (Int64) -> Void) { onProgress = p }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        onProgress(totalBytesSent)
    }
}

// MARK: - Server address rules

enum ShareServerAddress {
    /// A usable server base URL, or an error explaining why not. HTTPS is
    /// required except for a development server on this Mac.
    static func validate(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ShareError.notConfigured }
        guard var c = URLComponents(string: trimmed), let scheme = c.scheme?.lowercased(),
              let host = c.host?.lowercased(), !host.isEmpty else {
            throw ShareError.server(status: 0, code: "bad_address", message: "That doesn't look like a server address (e.g. https://share.example.com).")
        }
        let loopback = host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
        guard scheme == "https" || (scheme == "http" && loopback) else { throw ShareError.insecureServer }
        c.path = c.path.hasSuffix("/") ? String(c.path.dropLast()) : c.path
        c.query = nil
        c.fragment = nil
        c.user = nil
        c.password = nil
        guard let url = c.url else { throw ShareError.insecureServer }
        return url
    }

    static func watchURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.user == nil, url.password == nil,
              (try? validate(raw)) != nil else { return nil }
        return url
    }

    /// "scheme://host[:port]" — the key credentials are stored under.
    static func origin(of url: URL) -> String {
        var s = "\(url.scheme ?? "https")://\(url.host ?? "")"
        if let p = url.port { s += ":\(p)" }
        return s
    }
}
