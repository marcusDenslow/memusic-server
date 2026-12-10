import Foundation
import MeMusicCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// slskd's REST API (v0), as the server uses it. Field names match its camelCase JSON; anything not every version
/// sends is optional, so one missing field can't break decoding. (The Mac Helper has its own copy in API.swift.)
public struct Slskd: Sendable {
    public let base: URL
    public let key: String

    /// `url` is slskd's address without the /api/v0 part: "http://slskd:5030".
    public init(url: URL, key: String) {
        base = url.appending(path: "api/v0")
        self.key = key
    }

    public struct Failure: LocalizedError {
        public let status: Int
        public let body: String
        public var errorDescription: String? { body.isEmpty ? "slskd answered \(status)" : "slskd answered \(status): \(body)" }
    }

    // MARK: Calls

    public func server() async throws -> ServerState { try await request("GET", ["server"]) }

    public func startSearch(_ text: String, timeout: Int = 15000, responseLimit: Int = 250) async throws -> SearchInfo {
        try await request("POST", ["searches"], body: SearchRequest(searchText: text, searchTimeout: timeout, responseLimit: responseLimit))
    }

    public func search(_ id: UUID) async throws -> SearchInfo { try await request("GET", ["searches", id.uuidString]) }

    public func responses(_ id: UUID) async throws -> [PeerResponse] {
        try await request("GET", ["searches", id.uuidString, "responses"])
    }

    /// Stops a search early; slskd keeps what arrived.
    public func stopSearch(_ id: UUID) async throws { _ = try await raw("PUT", ["searches", id.uuidString]) }

    public func deleteSearch(_ id: UUID) async throws { _ = try await raw("DELETE", ["searches", id.uuidString]) }

    /// Everything in one remote folder (a search only returns the files whose names matched).
    public func directory(_ username: String, _ directory: String) async throws -> [PeerFile] {
        let data = try await raw("POST", ["users", username, "directory"], body: DirectoryRequest(directory: directory))
        let listing = (try? JSONDecoder().decode([DirectoryListing].self, from: data)).flatMap(\.first)
            ?? (try? JSONDecoder().decode(DirectoryListing.self, from: data))
        // In a listing the names may be bare; give them the full remote path.
        return (listing?.files ?? []).map { f in
            f.filename.contains("\\") ? f : PeerFile(filename: directory + "\\" + f.filename, size: f.size, bitRate: f.bitRate,
                                                    bitDepth: f.bitDepth, sampleRate: f.sampleRate, length: f.length,
                                                    isVariableBitRate: f.isVariableBitRate)
        }
    }

    public func enqueue(_ username: String, _ files: [PeerFile]) async throws {
        _ = try await raw("POST", ["transfers", "downloads", username], body: files.map { EnqueueFile(filename: $0.filename, size: $0.size) })
    }

    /// Every download slskd knows of, flattened.
    public func downloads() async throws -> [Transfer] {
        let users: [DownloadUser] = try await request("GET", ["transfers", "downloads"])
        return users.flatMap { $0.directories.flatMap(\.files) }
    }

    public func cancel(_ transfer: Transfer) async throws {
        _ = try await raw("DELETE", ["transfers", "downloads", transfer.username, transfer.id])
    }

    /// Cancels and forgets (removes it from slskd's list).
    public func remove(_ transfer: Transfer) async throws {
        var url = path(["transfers", "downloads", transfer.username, transfer.id])
        url.append(queryItems: [URLQueryItem(name: "remove", value: "true")])
        _ = try await send("DELETE", url, body: Optional<Int>.none)
    }

    // MARK: Shapes

    public struct ServerState: Decodable, Sendable {
        public let state: String?
        public let username: String?
        public let isLoggedIn: Bool?
    }

    struct SearchRequest: Encodable {
        let searchText: String
        var searchTimeout = 15000
        var responseLimit = 250
        var fileLimit = 20000
        var filterResponses = true
        var minimumResponseFileCount = 1
    }

    public struct SearchInfo: Decodable, Sendable {
        public let id: UUID
        public let state: String
        public let responseCount: Int?
        public let fileCount: Int?

        /// States are flags serialised as text: "InProgress", "Completed, TimedOut", "Completed, ResponseLimitReached"…
        public var isComplete: Bool { state.contains("Completed") }
    }

    struct DirectoryRequest: Encodable { let directory: String }

    struct DirectoryListing: Decodable {
        let name: String
        let files: [PeerFile]
    }

    struct EnqueueFile: Encodable {
        let filename: String
        let size: Int64
    }

    struct DownloadUser: Decodable {
        let username: String
        let directories: [DownloadDirectory]
    }

    struct DownloadDirectory: Decodable {
        let directory: String
        let files: [Transfer]
    }

    public struct Transfer: Decodable, Equatable, Sendable {
        public let id: String
        public let username: String
        public let filename: String
        public let size: Int64
        /// "Queued, Remotely", "InProgress", "Completed, Succeeded", "Completed, Errored", "Completed, Rejected"…
        public let state: String
        public let bytesTransferred: Int64
        public let averageSpeed: Double?
        public let percentComplete: Double?
        public let placeInQueue: Int?
        /// Why it failed, in the sharer's words when they refused ("Too many megabytes", "File not shared"…).
        public let exception: String?

        public var key: String { username + "|" + filename }
        public var isFinished: Bool { state.contains("Completed") }
        public var succeeded: Bool { state.contains("Succeeded") }
        public var isQueued: Bool { state.contains("Queued") || state.contains("Requested") || state.contains("Initializing") }

        /// The sharer's reason, in plain words. Most refusals are their per-person limits, not anything wrong here.
        public var failure: String {
            let reason = (exception ?? "").lowercased()
            if reason.contains("too many megabytes") || reason.contains("too many files") { return "The sharer's limit for you is full" }
            if reason.contains("not shared") { return "The sharer no longer has this file" }
            if reason.contains("banned") || reason.contains("not allowed") { return "The sharer doesn't send to you" }
            if reason.contains("connection") || reason.contains("unreachable") { return "Couldn't connect to the sharer" }
            if state.contains("TimedOut") { return "The sharer stopped answering" }
            if state.contains("Cancelled") { return "Cancelled" }
            return exception.map { "Failed: \($0)" } ?? "Download failed"
        }
    }

    // MARK: Plumbing

    // Path segments are encoded one at a time: Soulseek usernames can contain spaces, slashes, anything.
    private func path(_ segments: [String]) -> URL {
        segments.reduce(base) { $0.appending(component: $1) }
    }

    private func request<T: Decodable>(_ method: String, _ segments: [String], body: (some Encodable)? = Optional<Int>.none) async throws -> T {
        try await JSONDecoder().decode(T.self, from: raw(method, segments, body: body))
    }

    private func raw(_ method: String, _ segments: [String], body: (some Encodable)? = Optional<Int>.none) async throws -> Data {
        try await send(method, path(segments), body: body)
    }

    private func send(_ method: String, _ url: URL, body: (some Encodable)?) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        req.setValue(key, forHTTPHeaderField: "X-API-Key")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else {
            throw Failure(status: status, body: String(decoding: data.prefix(300), as: UTF8.self))
        }
        return data
    }
}
