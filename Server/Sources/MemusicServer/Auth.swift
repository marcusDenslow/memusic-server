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
        /// Removed by the owner: no phones, off the lists. Kept, so the name can't be joined with (what they got is
        /// still filed under it); inviting the name again brings them back.
        var removed: Bool?
        /// What the owner has them shown as. Only that: `name` is what everything of theirs is kept under.
        var called: String?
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
        /// The device that asked for it (`ownCode`): unpaired since, its code is no good either.
        var by: String?
    }

    private var codes: [String: PendingCode] = [:] {
        didSet { codesFile.save(codes) }
    }
    private var failedPairs: [Double] = []
    /// Told when someone is taken off the server, before the owner hears it's done (Social forgets them).
    private var onRemoved: (@Sendable (String) async -> Void)?
    public nonisolated let adminToken: String
    /// A demo server's fixed code (MEMUSIC_REVIEW_CODE): works any number of times, never expires.
    private let reviewCode: String?

    public init(config: ServerConfig) throws {
        reviewCode = config.reviewCode
        devicesFile = JSONFile(url: config.data.appending(path: "devices.json"), secret: true)
        usersFile = JSONFile(url: config.data.appending(path: "users.json"), secret: true)
        codesFile = JSONFile(url: config.data.appending(path: "pairing-codes.json"), secret: true)
        // Without these it doesn't start: with nobody on the server, everything of theirs would be cleared away.
        devices = try devicesFile.read() ?? []
        users = try usersFile.read() ?? []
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

    /// Which of somebody's devices this is, to keep with what it asks for: made from its token, which stays out of other files.
    func device(_ token: String?) -> String? {
        guard let token else { return nil }
        return devices.first { $0.token == token }.map(Self.id)
    }

    private static func id(_ device: Device) -> String {
        var hasher = SHA256Hasher()
        hasher.update(Data(device.token.utf8))
        return String(hasher.finish().prefix(16))
    }

    /// Quiet for this long, a device doesn't hold on to its music: another of the same person's may have it.
    static let quiet: TimeInterval = 3 * 86400

    /// Who gets what's ready, seen from one of a person's devices: what the `others` asked for is kept for them, and with
    /// `alone` everything is this one's. Another counts for as long as it's heard from: not once it's been quiet for days, or
    /// a device of the same name was paired after its last word (the app deleted and installed again).
    func pile(for user: String, device: String, now: Double = Date().timeIntervalSince1970) -> (others: Set<String>, alone: Bool) {
        let rest = devices.filter { ($0.user ?? owner) == user && Self.id($0) != device }
        let heard = rest.filter { one in
            let last = one.lastSeen ?? one.paired
            return now - last < Self.quiet && !devices.contains { ($0.user ?? owner) == user && $0.name == one.name && $0.paired > last }
        }
        return (Set(heard.map(Self.id)), rest.isEmpty)
    }

    // MARK: Users

    public var owner: String { users.first { $0.owner == true }?.name ?? "owner" }

    /// A user's place in line. Unknown users (removed since) go last.
    public func priority(_ user: String?) -> Int {
        guard let user else { return users.first { $0.owner == true }?.priority ?? Self.ownerPriority }
        return users.first { $0.name == user }?.priority ?? Int.min / 2
    }

    public func isOwner(_ user: String?) -> Bool { user == nil || user == owner }

    /// Everyone on the server now: not those the owner removed.
    var names: Set<String> { Set(users.filter { $0.removed != true }.map(\.name)) }

    /// Those who are shown as something else than their name.
    var called: [String: String] { Dictionary(users.compactMap { u in u.called.map { (u.name, $0) } }, uniquingKeysWith: { a, _ in a }) }

    /// Shows someone as this from now on, or by their own name again (nil, or nothing). false: there's nobody by that name.
    func call(_ name: String, _ text: String?) throws -> Bool {
        guard let i = users.firstIndex(where: { $0.name == name && $0.removed != true }) else { return false }
        let new = Social.line(text, 40)
        if let new, users.contains(where: { u in u.name != name && u.removed != true && [u.name, u.called].contains { $0?.lowercased() == new.lowercased() } }) {
            throw HTTPError(.conflict, message: "Somebody else is called that already.")
        }
        users[i].called = new == name ? nil : new
        usersFile.save(users)
        return true
    }

    func whenRemoved(_ action: @escaping @Sendable (String) async -> Void) { onRemoved = action }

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
            throw HTTPError(.badRequest, message: "Names can be 1 to 40 characters, with no slashes.")
        }
        if let i = users.firstIndex(where: { $0.name == name }) {
            if let priority { users[i].priority = priority }
            if users[i].removed == true {
                users[i].removed = nil
                log("user \(name) is back")
            }
            usersFile.save(users)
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
        users.filter { $0.removed != true }.sorted { $0.priority != $1.priority ? $0.priority > $1.priority : $0.created < $1.created }.map { u in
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
            guard (1 ... 30).contains(days) else { throw HTTPError(.badRequest, message: "Invites can last 1 to 30 days.") }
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

    /// For another device of the same person's, asked for by one they have: always for the one asking, never for somebody
    /// else and never a new user. It only travels in a link or a QR code, so it's as long as an invite's, and gone in ten
    /// minutes. One at a time for each device: a new one replaces the last.
    func ownCode(for token: String?, urls: [String]) throws -> PairCode {
        guard let asking = devices.first(where: { $0.token == token }) else {
            throw HTTPError(.forbidden, message: "Only a paired device can add another.")
        }
        let device = Self.id(asking), user = asking.user ?? owner
        let now = Date().timeIntervalSince1970
        codes = codes.filter { $0.value.expires > now && $0.value.by != device }
        let code = randomToken(24)
        codes[code] = PendingCode(expires: now + 600, user: user, by: device)
        log("code for another device of \(user)'s, 10 minutes")
        return PairCode(code: code, expires: now + 600, urls: urls)
    }

    /// Six digits are only safe if guessing is slow: after five wrong codes in a minute, everyone with a short code waits.
    /// An invite's long code can't be guessed, so it never waits and a wrong one isn't counted: otherwise anyone who can
    /// reach the server could keep every invite from working, with five wrong codes a minute.
    func pair(code: String, device: String, from address: String?) throws -> String {
        let now = Date().timeIntervalSince1970
        let guessable = code.count < 20
        failedPairs = failedPairs.filter { now - $0 < 60 }
        guard !guessable || failedPairs.count < 5 else { throw HTTPError(.tooManyRequests, message: "Too many wrong codes. Wait a minute.") }
        let user: String
        if let reviewCode, code == reviewCode {
            // A demo server's reviewers: their own user, never the owner.
            user = (try? addUser("review", priority: nil))?.name ?? "review"
        } else if let entry = codes[code], entry.expires > now, entry.by == nil || devices.contains(where: { Self.id($0) == entry.by }) {
            user = entry.user
            codes[code] = nil
        } else {
            if guessable { failedPairs.append(now) }
            log("pairing: wrong code from \(address ?? "unknown address")")
            throw HTTPError(.forbidden, message: "That code is wrong or has expired. Run `memusic pair` for a new one.")
        }
        return addDevice(device, for: user, from: address)
    }

    /// A new device's token, for a user that exists.
    private func addDevice(_ device: String, for user: String, from address: String?) -> String {
        let token = randomToken()
        devices.append(Device(token: token, name: String(device.prefix(60)), paired: Date().timeIntervalSince1970, user: user))
        devicesFile.save(devices)
        log("paired \(device) for \(user) from \(address ?? "unknown address")")
        return token
    }

    // MARK: The owner's server page

    /// What stands for a device in lists: from its token, which never leaves the server.
    static func deviceID(_ token: String) -> String {
        var sha = SHA256Hasher()
        sha.update(Array(token.utf8))
        return String(sha.finish().prefix(16))
    }

    /// Everyone, highest priority first, with their phones. `current`: the token asking, to mark its own phone.
    func ownerUsers(current: String?) -> [ServerUser] {
        users.filter { $0.removed != true }
            .sorted { $0.priority != $1.priority ? $0.priority > $1.priority : $0.created < $1.created }
            .map { u in
                let usage = u.usage ?? Usage()
                let phones = devices.filter { ($0.user ?? owner) == u.name }.map {
                    ServerDevice(id: Self.deviceID($0.token), name: $0.name, paired: $0.paired, lastSeen: $0.lastSeen, current: $0.token == current)
                }
                var one = ServerUser(name: u.name, priority: u.priority, owner: u.owner == true, created: u.created, devices: phones,
                                  searches: usage.searches, requests: usage.requests, delivered: usage.delivered, bytes: usage.bytes,
                                  rejected: usage.rejected, lastActive: usage.lastActive)
                one.called = u.called
                return one
            }
    }

    /// One phone, by its id: unpaired at once.
    func unpair(id: String) -> Bool {
        guard let i = devices.firstIndex(where: { Self.deviceID($0.token) == id }) else { return false }
        let device = devices.remove(at: i)
        devicesFile.save(devices)
        log("unpaired \(device.name) of \(device.user ?? owner)")
        return true
    }

    /// Takes someone off the server: every phone of theirs unpaired, and off the lists. Never the owner. What they got
    /// stays filed under their name, which is why it isn't free for someone joining. What they shared with the others
    /// goes: invited again, they start from nothing shared.
    func removeUser(_ name: String) async throws -> Bool {
        guard !isOwner(name) else { throw HTTPError(.badRequest, message: "You can't remove the server's owner.") }
        guard let i = users.firstIndex(where: { $0.name == name && $0.removed != true }) else { return false }
        users[i].removed = true
        usersFile.save(users)
        let before = devices.count
        devices.removeAll { $0.user == name }
        devicesFile.save(devices)
        log("removed user \(name) (\(before - devices.count) phones unpaired)")
        await onRemoved?(name)
        return true
    }

    /// Someone leaving by themselves, for good: taken off like that, and nothing kept about them but the name, which stays
    /// taken as long as what they got is filed under it.
    func leave(_ name: String) async throws -> Bool {
        guard try await removeUser(name) else { return false }
        if let i = users.firstIndex(where: { $0.name == name }) {
            (users[i].usage, users[i].ntfy, users[i].called, users[i].priority) = (nil, nil, nil, 0)
            usersFile.save(users)
        }
        return true
    }

    // MARK: Joining

    /// Names a person joining can't have: anyone's who's a user already (whatever the case), and the ones the server
    /// keeps for itself.
    func nameTaken(_ name: String) -> Bool {
        let name = name.lowercased()
        return ["owner", "review"].contains(name) || name == owner.lowercased() || users.contains { $0.name.lowercased() == name }
    }

    /// Someone who joined from the Wi-Fi: always a new user, never a device added to one that exists. The check and
    /// the adding happen together, so two people can't end up with one name.
    func addJoiner(_ name: String, priority: Int, device: String, from address: String?) throws -> String {
        guard !nameTaken(name) else { throw HTTPError(.conflict, message: "That name's taken. Pick another.") }
        users.append(User(name: name, priority: priority, created: Date().timeIntervalSince1970))
        usersFile.save(users)
        log("added user \(name), priority \(priority) (joined from the Wi-Fi)")
        return addDevice(device, for: name, from: address)
    }

    /// A device let in whose phone never came for its token: unpaired again.
    func revoke(token: String) {
        let before = devices.count
        devices.removeAll { $0.token == token }
        if devices.count != before { devicesFile.save(devices) }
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

/// What went wrong on the server's side, in its log: which route, never whose or which song. What a phone did wrong it's told.
struct FailureLog<Context: RequestContext>: RouterMiddleware {
    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        do {
            let unsaved = Unsaved()
            let answer = try await Unsaved.$now.withValue(unsaved) { try await next(request, context) }
            guard unsaved.any, request.method != .get else { return answer }
            throw HTTPError(.init(code: 507, reasonPhrase: "Insufficient Storage"), message: "The server couldn't save that. Its disk may be full.")
        } catch {
            // `notYet`: right after a start, and nothing is wrong.
            let refused = (error as? Refusal)?.reason == .notYet || (error as? any HTTPResponseError).map { $0.status.code < 500 } ?? (error is CancellationError)
            if !refused { log("\(request.method) \(context.endpointPath ?? "?") failed: \(error)") }
            throw error
        }
    }
}

extension Request {
    var bearer: String? {
        let header = headers[.authorization] ?? ""
        return header.hasPrefix("Bearer ") ? String(header.dropFirst(7)) : nil
    }
}
