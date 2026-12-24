import Foundation
import Hummingbird
import MeMusicCore

/// Is a caller on the server's own network? Joining (`POST /v1/join`) is only for a phone on the same Wi-Fi: a
/// private address, not Tailscale (that's anyone the owner's tailnet lets in), and nothing that came through a proxy.
/// The Cloudflare tunnel and Caddy (tunnel.yml, https.yml) reach the server from inside the Docker network, so their
/// internet traffic arrives from a private address too: they're told apart by the headers every proxy adds.
public enum JoinGate {
    /// Headers a proxy puts on what it passes along. Any of them, and the caller isn't local.
    static let proxyHeaders: Set<String> = ["x-forwarded-for", "x-real-ip", "forwarded", "cf-connecting-ip"]

    /// `ip`: the connection's own address ("192.168.1.23", "fe80::1%en0"). `headers`: the request's, by name.
    public static func isLocal(ip: String?, headers: [String: String]) -> Bool {
        guard !headers.keys.contains(where: { proxyHeaders.contains($0.lowercased()) }) else { return false }
        guard let ip = ip?.split(separator: "%").first.map(String.init), !ip.isEmpty else { return false }
        if let v4 = ipv4(ip) { return privateV4(v4) }
        if let v6 = ipv6(ip) {
            // ::ffff:a.b.c.d is an IPv4 caller on a dual-stack socket.
            if v6[0 ..< 10].allSatisfy({ $0 == 0 }), v6[10] == 0xFF, v6[11] == 0xFF { return privateV4(Array(v6[12 ..< 16])) }
            return privateV6(v6)
        }
        return false
    }

    /// 10/8, 172.16/12, 192.168/16, 169.254/16 (link-local) and 127/8 (this machine). Not 100.64/10: that's Tailscale
    /// (and carrier-grade NAT), which counts as away from home.
    static func privateV4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        if b[0] == 100, (64 ... 127).contains(b[1]) { return false }
        return b[0] == 10 || (b[0] == 172 && (16 ... 31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
            || (b[0] == 169 && b[1] == 254) || b[0] == 127
    }

    /// fc00::/7 (unique local) and ::1. Not fd7a:115c:a1e0::/48, Tailscale's (and Headscale's) own IPv6 range, which
    /// sits inside fc00::/7.
    static func privateV6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        if b[0 ..< 6].elementsEqual([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]) { return false }
        if b[0 ..< 15].allSatisfy({ $0 == 0 }), b[15] == 1 { return true }
        return b[0] & 0xFE == 0xFC
    }

    static func ipv4(_ s: String) -> [UInt8]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { p in p.count <= 3 && p.allSatisfy(\.isASCII) ? UInt8(p) : nil }
        return bytes.count == 4 ? bytes : nil
    }

    static func ipv6(_ s: String) -> [UInt8]? {
        guard s.contains(":") else { return nil }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, s, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }
}

/// People on the server's own Wi-Fi asking to become users (MEMUSIC_JOIN). Each is a new user, at MEMUSIC_JOIN_PRIORITY,
/// with no more say than anyone invited: never a device added to a user that exists. With `ask`, a request waits up to
/// 15 minutes for the owner (from the phone, or `memusic joins approve NAME`) while the phone asking polls for the
/// answer; with `open`, they're in at once.
///
/// Requests are kept in data/join-requests.json, so one survives a restart. Approving makes the user and the device's
/// token at once; the token waits on the request until the phone collects it, once.
public actor Joins {
    struct Request: Codable {
        var id: String
        var secret: String
        var user: String
        var device: String
        var address: String
        var created: Double
        /// Waiting: when it lapses. Approved: when the token stops waiting to be collected.
        var expires: Double
        var state: State
        var token: String?
        /// When it was approved or denied, so the phone has a while to hear it.
        var answered: Double?
    }

    enum State: String, Codable { case waiting, approved, denied }

    /// How long a request waits for the owner, and an approved one for its phone.
    static let life: Double = 15 * 60
    /// How long "denied" and "expired" stay to be read before the request is forgotten.
    static let grace: Double = 60 * 60
    /// At most this many requests a minute, from everyone together, and this many waiting at once.
    static let perMinute = 5
    static let maxWaiting = 5

    private let auth: Auth
    private let config: ServerConfig
    private let notifier: Notifier?
    private let now: @Sendable () -> Double
    private let file: JSONFile<[Request]>
    private var requests: [Request] {
        didSet { file.save(requests) }
    }
    private var recent: [Double] = []
    /// Joining as the owner set it from their phone (data/join.json), over MEMUSIC_JOIN; nil: MEMUSIC_JOIN.
    private let settingFile: JSONFile<[String: String]>
    private var chosen: ServerConfig.JoinMode?

    /// What joining comes to now: the phone's choice or MEMUSIC_JOIN, and open only where it's allowed.
    public var mode: ServerConfig.JoinMode { config.effective(chosen ?? config.join) }

    init(config: ServerConfig, auth: Auth, notifier: Notifier?, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.config = config
        self.auth = auth
        self.notifier = notifier
        self.now = now
        file = JSONFile(url: config.data.appending(path: "join-requests.json"))
        requests = file.load() ?? []
        settingFile = JSONFile(url: config.data.appending(path: "join.json"))
        chosen = settingFile.load()?["mode"].flatMap(ServerConfig.JoinMode.init(rawValue:))
    }

    // MARK: The setting

    /// `GET /v1/owner/join`.
    func setting() -> JoinSetting {
        let picked = chosen ?? config.join
        return JoinSetting(mode: picked.rawValue, effective: mode.rawValue, openAllowed: config.openAllowed, fromPhone: chosen != nil)
    }

    /// `PUT /v1/owner/join`: kept on the server, over MEMUSIC_JOIN, until changed again. Off withdraws nobody's request:
    /// those waiting can still be answered.
    func set(_ new: ServerConfig.JoinMode) -> JoinSetting {
        chosen = new
        settingFile.save(["mode": new.rawValue])
        let now = mode
        log("joining set from the owner's phone: \(new.rawValue)\(now != new ? " (\(now.rawValue): MEMUSIC_PUBLIC isn't 1)" : "")")
        return setting()
    }

    public init(config: ServerConfig, auth: Auth) {
        self.init(config: config, auth: auth, notifier: Notifier(auth: auth, config: config))
    }

    // MARK: The phone asking

    /// `POST /v1/join`. `address` is the connection's own, `headers` the request's: see `JoinGate`.
    func request(_ body: JoinRequest, address: String?, headers: [String: String]) async throws -> JoinReply {
        let from = address ?? "unknown address"
        guard mode != .off else {
            log("join: refused \(body.user) from \(from): joining is off")
            throw HTTPError(.forbidden, message: "This server doesn't let people join. Ask its owner for an invite.")
        }
        guard JoinGate.isLocal(ip: address, headers: headers) else {
            log("join: refused \(body.user) from \(from)\(headers.keys.contains { JoinGate.proxyHeaders.contains($0.lowercased()) } ? " (through a proxy)" : ""): not on the server's Wi-Fi")
            throw HTTPError(.forbidden, message: "Only from the server's own Wi-Fi.")
        }
        await expire()
        let t = now()
        recent = recent.filter { t - $0 < 60 }
        guard recent.count < Self.perMinute else {
            log("join: refused \(body.user) from \(from): too many requests this minute")
            throw HTTPError(.tooManyRequests, message: "Too many people asked at once. Wait a minute and try again.")
        }
        recent.append(t)

        let user = try Self.validName(body.user)
        guard !Words.areFoul(user) else { throw HTTPError(.badRequest, message: "Pick another name.") }
        let device = Self.deviceName(body.device)
        log("join: \(user) asks from \(device) at \(from)")
        guard !(await auth.nameTaken(user)) else { throw taken(user, from) }
        // A name someone else is waiting with is taken too. The same phone asking again (a retry, the app restarted)
        // replaces its own request instead. Denied and lapsed requests hold no name: they can ask again.
        let lower = user.lowercased()
        let same = requests.firstIndex {
            $0.state == .waiting && $0.user.lowercased() == lower && $0.device == device && $0.address == from
        }
        let waiting = requests.indices.filter { requests[$0].state == .waiting && requests[$0].expires > t && $0 != same }
        if waiting.contains(where: { requests[$0].user.lowercased() == lower }) { throw taken(user, from) }

        if mode == .open {
            let token = try await auth.addJoiner(user, priority: config.joinPriority, device: device, from: from)
            log("join: \(user) joined (open)")
            return JoinReply(status: "joined", token: token, name: config.name, urls: config.urls)
        }

        guard waiting.count < Self.maxWaiting else {
            log("join: refused \(user) from \(from): \(Self.maxWaiting) already waiting")
            throw HTTPError(.tooManyRequests, message: "Too many people are waiting to be let in. Try again later.")
        }
        let request = Request(id: "j" + randomToken(10), secret: randomToken(), user: user, device: device, address: from,
                              created: t, expires: t + Self.life, state: .waiting)
        if let same { requests.remove(at: same) }
        requests.append(request)
        log("join: \(user) waiting for the owner (\(request.id))")
        await notifier?.joinRequest(user: user, device: device)
        return JoinReply(status: "waiting", id: request.id, secret: request.secret)
    }

    private func taken(_ user: String, _ from: String) -> HTTPError {
        log("join: refused \(user) from \(from): name taken")
        return HTTPError(.conflict, message: "That name's taken. Pick another.")
    }

    /// `GET /v1/join/{id}`: how it stands, after up to `wait` seconds for an answer. nil: no such request (or the
    /// wrong secret). An approved request's token goes out once; the request is gone after that.
    func poll(_ id: String, secret: String, wait: Double = 0) async -> JoinReply? {
        let deadline = now() + min(max(wait, 0), 30)
        while true {
            await expire()
            guard let i = requests.firstIndex(where: { $0.id == id }), Self.same(requests[i].secret, secret) else { return nil }
            let r = requests[i]
            switch r.state {
            case .approved:
                requests.remove(at: i)
                log("join: \(r.user) collected their token (\(r.id))")
                return JoinReply(status: "approved", token: r.token, name: config.name, urls: config.urls)
            case .denied:
                return JoinReply(status: "denied")
            case .waiting where r.expires <= now():
                return JoinReply(status: "expired")
            case .waiting:
                guard now() < deadline else { return JoinReply(status: "waiting", id: r.id) }
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return JoinReply(status: "waiting", id: r.id) }
            }
        }
    }

    /// `DELETE /v1/join/{id}`: the phone gave up. A token it never collected goes with it.
    func cancel(_ id: String, secret: String) async -> Bool {
        guard let i = requests.firstIndex(where: { $0.id == id }), Self.same(requests[i].secret, secret) else { return false }
        let r = requests.remove(at: i)
        if let token = r.token { await auth.revoke(token: token) }
        log("join: \(r.user) cancelled (\(r.id))")
        return true
    }

    // MARK: The owner answering

    /// `GET /v1/joins`: who's waiting, oldest first.
    func pending() async -> [JoinPending] {
        await expire()
        let t = now()
        return requests.filter { $0.state == .waiting && $0.expires > t }.sorted { $0.created < $1.created }
            .map { JoinPending(id: $0.id, user: $0.user, device: $0.device, address: $0.address, created: $0.created, expires: $0.expires) }
    }

    /// `POST /v1/joins/{id}/approve`: the user and their device's token, made now. False: no such request waiting.
    func approve(_ id: String) async throws -> Bool {
        await expire()
        guard let r = requests.first(where: { $0.id == id && $0.state == .waiting && $0.expires > now() }) else { return false }
        let token: String
        do {
            token = try await auth.addJoiner(r.user, priority: config.joinPriority, device: r.device, from: r.address)
        } catch {
            log("join: couldn't let \(r.user) in: the name was taken meanwhile")
            throw HTTPError(.conflict, message: "There's already someone called \(r.user) on the server. Turn this one away and they can ask again with a different name.")
        }
        // Looked up again: the request may have been cancelled during the await.
        guard let i = requests.firstIndex(where: { $0.id == id }) else {
            await auth.revoke(token: token)
            return false
        }
        let t = now()
        requests[i].state = .approved
        requests[i].token = token
        requests[i].answered = t
        requests[i].expires = t + Self.life
        log("join: \(r.user) approved (\(r.id)), priority \(config.joinPriority)")
        return true
    }

    /// `POST /v1/joins/{id}/deny`.
    func deny(_ id: String) async -> Bool {
        await expire()
        guard let i = requests.firstIndex(where: { $0.id == id && $0.state == .waiting }) else { return false }
        requests[i].state = .denied
        requests[i].answered = now()
        log("join: \(requests[i].user) denied (\(id))")
        return true
    }

    // MARK: Housekeeping

    /// Forgets what's run out: a waiting or denied request an hour after it lapsed or was answered (time for the
    /// phone to hear it); an approved one whose phone never came for its token, with that token unpaired again.
    private func expire() async {
        let t = now()
        var revoked: [String] = []
        let before = requests.count
        var kept: [Request] = []
        for r in requests {
            switch r.state {
            case .waiting where r.expires + Self.grace <= t, .denied where (r.answered ?? r.expires) + Self.grace <= t:
                log("join: \(r.user)'s request \(r.state == .denied ? "denied" : "expired") and forgotten (\(r.id))")
            case .approved where r.expires <= t:
                if let token = r.token { revoked.append(token) }
                log("join: \(r.user) was let in but their phone never came for it: unpaired (\(r.id))")
            default:
                kept.append(r)
            }
        }
        if kept.count != before { requests = kept }
        for token in revoked { await auth.revoke(token: token) }
    }

    /// A new user's name: what any user's name may be (1–40 characters), in letters, digits, spaces, - and _.
    static func validName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 40 else {
            throw HTTPError(.badRequest, message: "Names can be 1 to 40 characters.")
        }
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_" }) else {
            throw HTTPError(.badRequest, message: "Names can only have letters, numbers, spaces, dashes and underscores.")
        }
        return name
    }

    /// What the phone calls itself, fit for a log line and a notification's title.
    static func deviceName(_ name: String) -> String {
        let clean = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? "a phone" : String(clean.prefix(60))
    }

    /// Compares secrets in the same time whatever they hold.
    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
