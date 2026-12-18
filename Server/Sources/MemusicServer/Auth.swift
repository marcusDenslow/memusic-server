import Foundation
import Hummingbird
import MeMusicCore

/// Who may talk to the server, and who they are. The server's own token (data/admin-token, readable only by whoever
/// runs it) is what the command line on the same machine uses; it can mint one-time pairing codes, which a phone
/// swaps for a token of its own.
///
/// Every phone belongs to a **user**. Users see only their own requests, inbox and imports, and take turns at the
/// sources by **priority** (higher first). The server's owner is the user that existed before there were users;
/// `memusic pair --user NAME` adds others.
public actor Auth {
    struct Device: Codable {
        var token: String
        var name: String
        var paired: Double
        var lastSeen: Double?
        /// Older servers had no users: those devices belong to the owner.
        var user: String?
    }

    public struct Usage: Codable, Sendable {
        public var searches = 0
        public var requests = 0
        public var delivered = 0
        public var bytes: Int64 = 0
        /// Copies thrown out by the check (fakes, won't play).
        public var rejected = 0
        public var lastActive: Double?
    }

    struct User: Codable {
        var name: String
        var priority: Int
        var owner: Bool?
        var created: Double
        var usage: Usage?
        /// Where their notifications go: an ntfy topic URL, set from the app.
        var ntfy: String?
    }

    public enum Event: Sendable { case search, request, delivered(bytes: Int64), rejected }

    /// The owner's default: ahead of everyone added later (0).
    public static let ownerPriority = 10

    private let devicesFile: JSONFile<[Device]>
    private let usersFile: JSONFile<[User]>
    /// Pairing codes waiting to be used: on disk, so an invite sent days ago survives a restart or an update.
    private let codesFile: JSONFile<[String: PendingCode]>
    private var devices: [Device]
    private var users: [User]
    struct PendingCode: Codable {
        var expires: Double
        var user: String
    }

    private var codes: [String: PendingCode] = [:] {
        didSet { codesFile.save(codes) }
    }
    private var failedPairs: [Double] = []
    public nonisolated let adminToken: String
    /// A demo server's fixed code (MEMUSIC_REVIEW_CODE): works any number of times, never expires.
    private let reviewCode: String?

    public init(config: ServerConfig) throws {
        reviewCode = config.reviewCode
        devicesFile = JSONFile(url: config.data.appending(path: "devices.json"))
        usersFile = JSONFile(url: config.data.appending(path: "users.json"))
        codesFile = JSONFile(url: config.data.appending(path: "pairing-codes.json"))
        devices = devicesFile.load() ?? []
        users = usersFile.load() ?? []
        adminToken = try Self.loadAdminToken(config.data.appending(path: "admin-token"))
        if !users.contains(where: { $0.owner == true }) {
            users.insert(User(name: "owner", priority: Self.ownerPriority, owner: true, created: Date().timeIntervalSince1970), at: 0)
        }
        let owner = users.first { $0.owner == true }!.name
        for i in devices.indices where devices[i].user == nil { devices[i].user = owner }
        usersFile.save(users)
        devicesFile.save(devices)
        let now = Date().timeIntervalSince1970
        codes = (codesFile.load() ?? [:]).filter { $0.value.expires > now }
    }

    /// Created on first start, mode 0600.
    static func loadAdminToken(_ url: URL) throws -> String {
        if let existing = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            return existing
        }
        let token = randomToken()
        try token.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return token
    }

    public enum Caller: Sendable {
        /// The command line on the server: sees everyone's, acts as the owner.
        case admin
        case user(String)
        case nobody
    }

    func caller(_ token: String?) -> Caller {
        guard let token, !token.isEmpty else { return .nobody }
        if token == adminToken { return .admin }
        guard let i = devices.firstIndex(where: { $0.token == token }) else { return .nobody }
        let now = Date().timeIntervalSince1970
        // Don't rewrite the file on every request: once a minute is plenty for "last seen".
        if now - (devices[i].lastSeen ?? 0) > 60 {
            devices[i].lastSeen = now
            devicesFile.save(devices)
        }
        return .user(devices[i].user ?? owner)
    }

    // MARK: Users

    public var owner: String { users.first { $0.owner == true }?.name ?? "owner" }

    /// A user's place in line. Unknown users (removed since) go last.
    public func priority(_ user: String?) -> Int {
        guard let user else { return users.first { $0.owner == true }?.priority ?? Self.ownerPriority }
        return users.first { $0.name == user }?.priority ?? Int.min / 2
    }

    public func isOwner(_ user: String?) -> Bool { user == nil || user == owner }

    /// Every user's priority, by name.
    public func priorities() -> [String: Int] {
        Dictionary(users.map { ($0.name, $0.priority) }, uniquingKeysWith: { a, _ in a })
    }

    /// The `Requester` for work done on a caller's behalf.
    public func requester(_ user: String?, background: Bool) -> Requester {
        Requester(user: user ?? owner, priority: priority(user), background: background)
    }

    public func count(_ user: String?, _ event: Event) {
        let name = user ?? owner
        guard let i = users.firstIndex(where: { $0.name == name }) else { return }
        var u = users[i].usage ?? Usage()
        switch event {
        case .search: u.searches += 1
        case .request: u.requests += 1
        case let .delivered(bytes): u.delivered += 1; u.bytes += bytes
        case .rejected: u.rejected += 1
        }
        u.lastActive = Date().timeIntervalSince1970
        users[i].usage = u
        usersFile.save(users)
    }

    @discardableResult
    func addUser(_ name: String, priority: Int?) throws -> User {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 40, !name.contains("/") else {
            throw HTTPError(.badRequest, message: "A user name is 1–40 characters, no slashes.")
        }
        if let i = users.firstIndex(where: { $0.name == name }) {
            if let priority { users[i].priority = priority; usersFile.save(users) }
            return users[i]
        }
        let user = User(name: name, priority: priority ?? 0, created: Date().timeIntervalSince1970)
        users.append(user)
        usersFile.save(users)
        log("added user \(name), priority \(user.priority)")
        return user
    }

    /// A user's ntfy topic URL (nil = the owner's default from MEMUSIC_NTFY_URL, or none).
    public func ntfy(_ user: String?) -> String? {
        let name = user ?? owner
        return users.first { $0.name == name }?.ntfy
    }

    func setNtfy(_ user: String?, _ url: String?) {
        let name = user ?? owner
        guard let i = users.firstIndex(where: { $0.name == name }) else { return }
        users[i].ntfy = url
        usersFile.save(users)
        log("user \(name): notifications \(url == nil ? "off" : "on")")
    }

    func setPriority(_ name: String, _ priority: Int) -> Bool {
        guard let i = users.firstIndex(where: { $0.name == name }) else { return false }
        users[i].priority = priority
        usersFile.save(users)
        log("user \(name): priority \(priority)")
        return true
    }

    public struct UserSummary: Codable, Sendable, ResponseEncodable {
        public var name: String
        public var priority: Int
        public var owner: Bool
        public var devices: [String]
        public var usage: Usage
    }

    func userList() -> [UserSummary] {
        users.sorted { $0.priority != $1.priority ? $0.priority > $1.priority : $0.created < $1.created }.map { u in
            UserSummary(name: u.name, priority: u.priority, owner: u.owner == true,
                        devices: devices.filter { ($0.user ?? owner) == u.name }.map(\.name), usage: u.usage ?? Usage())
        }
    }

    // MARK: Pairing

    /// Without `days`: six digits for typing in, good for ten minutes. With `days` (an invite to send someone):
    /// 24 random characters (about 120 bits) that only travel inside a link, so they can last that long even on a
    /// server the internet can reach. Either kind works once.
    func newCode(urls: [String], user: String?, priority: Int?, days: Int?) throws -> PairCode {
        let user = try addUser(user ?? owner, priority: priority).name
        let now = Date().timeIntervalSince1970
        codes = codes.filter { $0.value.expires > now }
        var code: String
        let life: Double
        if let days {
            guard (1 ... 30).contains(days) else { throw HTTPError(.badRequest, message: "An invite lasts 1–30 days.") }
            code = randomToken(24)
            life = Double(days) * 86400
        } else {
            repeat { code = String(format: "%06d", Int.random(in: 0 ... 999_999)) } while codes[code] != nil
            life = 600
        }
        codes[code] = PendingCode(expires: now + life, user: user)
        log("pairing code for \(user), \(days.map { "\($0)-day invite" } ?? "10 minutes")")
        return PairCode(code: code, expires: now + life, urls: urls)
    }

    /// Six digits are only safe if guessing is slow: after five wrong codes in a minute, everyone waits.
    func pair(code: String, device: String, from address: String?) throws -> String {
        let now = Date().timeIntervalSince1970
        failedPairs = failedPairs.filter { now - $0 < 60 }
        guard failedPairs.count < 5 else { throw HTTPError(.tooManyRequests, message: "Too many wrong codes. Wait a minute.") }
        let user: String
        if let reviewCode, code == reviewCode {
            // A demo server's reviewers: their own user, never the owner.
            user = (try? addUser("review", priority: nil))?.name ?? "review"
        } else if let entry = codes[code], entry.expires > now {
            user = entry.user
            codes[code] = nil
        } else {
            failedPairs.append(now)
            log("pairing: wrong code from \(address ?? "unknown address")")
            throw HTTPError(.forbidden, message: "That code is wrong or has expired. Run `memusic pair` for a new one.")
        }
        let token = randomToken()
        devices.append(Device(token: token, name: String(device.prefix(60)), paired: now, user: user))
        devicesFile.save(devices)
        log("paired \(device) for \(user) from \(address ?? "unknown address")")
        return token
    }

    public struct DeviceSummary: Codable, Sendable, ResponseEncodable {
        public var name: String
        public var paired: Double
        public var lastSeen: Double?
        public var user: String?
    }

    func list() -> [DeviceSummary] {
        devices.map { DeviceSummary(name: $0.name, paired: $0.paired, lastSeen: $0.lastSeen, user: $0.user ?? owner) }
    }

    /// Phones are often all called "iPhone": `user` narrows it to one person's.
    func unpair(name: String, user: String?) -> Int {
        let before = devices.count
        devices.removeAll { $0.name == name && (user == nil || ($0.user ?? owner) == user) }
        devicesFile.save(devices)
        return before - devices.count
    }
}

/// Bearer token on every route behind it.
struct TokenMiddleware<Context: RequestContext>: RouterMiddleware {
    let auth: Auth
    var adminOnly = false

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        switch await auth.caller(request.bearer) {
        case .nobody:
            throw HTTPError(.unauthorized, message: "Not paired with this server.")
        case .user where adminOnly:
            throw HTTPError(.forbidden, message: "Only the server's own command line can do that.")
        default:
            return try await next(request, context)
        }
    }
}

extension Request {
    var bearer: String? {
        let header = headers[.authorization] ?? ""
        return header.hasPrefix("Bearer ") ? String(header.dropFirst(7)) : nil
    }
}
