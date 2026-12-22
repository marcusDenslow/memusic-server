import Foundation
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// Joining from the Wi-Fi: only from a private address that didn't come through a proxy, only ever as a new user, and
/// (asking) only once the owner says so, with the token handed out once.
@Suite struct JoinTests {
    /// A clock the test moves along.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = 1_800_000_000.0
        var now: Double { lock.withLock { t } }
        func advance(_ seconds: Double) { lock.withLock { t += seconds } }
    }

    struct Server {
        let config: ServerConfig
        let auth: Auth
        let joins: Joins
        let clock: Clock
        let root: URL
    }

    /// A server of its own in a temporary folder, with these MEMUSIC_* settings.
    static func server(_ env: [String: String] = [:]) throws -> Server {
        let root = FileManager.default.temporaryDirectory.appending(path: "join-\(UUID().uuidString)")
        let config = ServerConfig.fromEnvironment(env.merging(["MEMUSIC_DATA": root.path, "MEMUSIC_NAME": "Test",
                                                               "MEMUSIC_URLS": "http://192.168.1.2:8484"]) { a, _ in a })
        try config.prepare()
        let auth = try Auth(config: config)
        let clock = Clock()
        return Server(config: config, auth: auth, joins: Joins(config: config, auth: auth, notifier: nil, now: { clock.now }),
                      clock: clock, root: root)
    }

    static let ask = ["MEMUSIC_JOIN": "ask"]
    static let open = ["MEMUSIC_JOIN": "open", "MEMUSIC_PUBLIC": "1"]
    static let wifi = "192.168.1.23"

    /// The status an HTTP error carries; nil when nothing was thrown.
    static func status(_ work: () async throws -> some Any) async -> HTTPResponse.Status? {
        do { _ = try await work(); return nil } catch let error as HTTPError { return error.status } catch { return .internalServerError }
    }

    static func ask(_ s: Server, _ user: String, device: String = "iPhone", from: String? = wifi,
                    headers: [String: String] = [:]) async throws -> JoinReply {
        try await s.joins.request(JoinRequest(user: user, device: device), address: from, headers: headers)
    }

    // MARK: Who's local

    @Test func privateAddressesAreLocal() {
        for ip in ["10.0.0.5", "172.16.0.1", "172.31.255.254", "192.168.68.100", "169.254.3.4", "127.0.0.1", "::1",
                   "fd12:3456:789a::1", "fc00::5", "::ffff:192.168.1.9"] {
            #expect(JoinGate.isLocal(ip: ip, headers: [:]), "\(ip)")
        }
    }

    @Test func tailscaleAndTheInternetAreNot() {
        for ip in ["100.64.0.1", "100.100.100.100", "100.127.255.254", "8.8.8.8", "203.0.113.9", "172.32.0.1", "172.15.0.1",
                   "192.169.0.1", "fd7a:115c:a1e0::1", "fd7a:115c:a1e0:ab12::7", "2001:db8::1", "::ffff:8.8.8.8", "fe80::1%en0",
                   "", "not an address", "1.2.3", "1.2.3.400"] {
            #expect(!JoinGate.isLocal(ip: ip, headers: [:]), "\(ip)")
        }
        #expect(!JoinGate.isLocal(ip: nil, headers: [:]))
    }

    /// The tunnel and Caddy reach the server from inside the Docker network: what gives them away is their headers.
    @Test func aProxiedRequestIsNot() {
        for header in ["X-Forwarded-For", "x-real-ip", "Forwarded", "CF-Connecting-IP"] {
            #expect(!JoinGate.isLocal(ip: "172.18.0.3", headers: [header: "203.0.113.9"]), "\(header)")
        }
        #expect(JoinGate.isLocal(ip: "172.18.0.3", headers: ["User-Agent": "meMusic"]))
    }

    // MARK: Names

    @Test func takenReservedAndPendingNamesAreRefused() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        _ = try await s.auth.newCode(urls: [], user: "Ola", priority: nil, days: 7)
        // A minute between each: five asks a minute is all anyone gets.
        for name in ["ola", "OLA", "owner", "Owner", "review", "REVIEW"] {
            s.clock.advance(61)
            #expect(await Self.status { try await Self.ask(s, name) } == .conflict, "\(name)")
        }
        s.clock.advance(61)
        _ = try await Self.ask(s, "Sam", device: "Sam's iPhone", from: "192.168.1.30")
        // Someone else asking with a name that's waiting.
        #expect(await Self.status { try await Self.ask(s, "sam", device: "Other iPhone", from: "192.168.1.31") } == .conflict)
        #expect(await s.joins.pending().count == 1)

        for bad in ["", "   ", "a/b", "dot.name", "semi;colon", String(repeating: "x", count: 41)] {
            s.clock.advance(61)
            #expect(await Self.status { try await Self.ask(s, bad) } == .badRequest, "\(bad)")
        }
    }

    @Test func theSamePhoneAskingAgainReplacesItsRequest() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let first = try await Self.ask(s, "Sam")
        let second = try await Self.ask(s, "Sam")
        #expect(second.status == "waiting")
        #expect(first.id != second.id)
        #expect(await s.joins.pending().map(\.id) == [second.id!])
        #expect(await s.joins.poll(first.id!, secret: first.secret!) == nil)
    }

    // MARK: Modes

    @Test func offRefuses() async throws {
        let s = try Self.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        #expect(await s.joins.mode == .off)
        #expect(await Self.status { try await Self.ask(s, "Sam") } == .forbidden)
    }

    @Test func notFromTheWiFiRefuses() async throws {
        let s = try Self.server(Self.open)
        defer { try? FileManager.default.removeItem(at: s.root) }
        #expect(await Self.status { try await Self.ask(s, "Sam", from: "100.64.0.7") } == .forbidden)
        #expect(await Self.status { try await Self.ask(s, "Sam", from: "8.8.8.8") } == .forbidden)
        #expect(await Self.status { try await Self.ask(s, "Sam", from: "172.18.0.3", headers: ["X-Forwarded-For": "203.0.113.9"]) } == .forbidden)
        #expect(await Self.status { try await Self.ask(s, "Sam", from: nil) } == .forbidden)
    }

    @Test func openLetsThemInAtOnceAsANewLowPriorityUser() async throws {
        let s = try Self.server(Self.open)
        defer { try? FileManager.default.removeItem(at: s.root) }
        #expect(await s.joins.mode == .open)
        let reply = try await Self.ask(s, "Sam")
        #expect(reply.status == "joined")
        #expect(reply.name == "Test")
        #expect(reply.urls == ["http://192.168.1.2:8484"])
        let token = try #require(reply.token)
        guard case let .user(name) = await s.auth.caller(token) else { Issue.record("the token isn't a user's"); return }
        #expect(name == "Sam")
        #expect(await s.auth.priority("Sam") == -1)
        #expect(await !s.auth.isOwner("Sam"))
        // Their name is theirs now.
        #expect(await Self.status { try await Self.ask(s, "sam", device: "Another") } == .conflict)
    }

    @Test func openWithoutMemusicPublic1Asks() async throws {
        for exposure in ["2", "3", "4", "5", nil] {
            var env = ["MEMUSIC_JOIN": "open"]
            env["MEMUSIC_PUBLIC"] = exposure
            let s = try Self.server(env)
            defer { try? FileManager.default.removeItem(at: s.root) }
            #expect(s.config.join == .open)
            #expect(await s.joins.mode == .ask)
            #expect(try await Self.ask(s, "Sam").status == "waiting")
        }
    }

    @Test func joinPriorityIsTheirs() async throws {
        let s = try Self.server(["MEMUSIC_JOIN": "open", "MEMUSIC_PUBLIC": "1", "MEMUSIC_JOIN_PRIORITY": "-5"])
        defer { try? FileManager.default.removeItem(at: s.root) }
        _ = try await Self.ask(s, "Sam")
        #expect(await s.auth.priority("Sam") == -5)
    }

    // MARK: Asking

    @Test func approvedTokenIsCollectedOnce() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let reply = try await Self.ask(s, "Sam", device: "Sam's iPhone")
        #expect(reply.status == "waiting")
        #expect(reply.token == nil)
        let id = try #require(reply.id), secret = try #require(reply.secret)
        #expect(await s.joins.poll(id, secret: secret)?.status == "waiting")
        #expect(await s.joins.poll(id, secret: "wrong") == nil)

        let pending = await s.joins.pending()
        #expect(pending.map(\.user) == ["Sam"])
        #expect(pending.first?.device == "Sam's iPhone")
        #expect(pending.first?.address == Self.wifi)
        // Nobody's a user until the owner says so.
        #expect(await !s.auth.nameTaken("Sam"))

        #expect(try await s.joins.approve(id))
        #expect(await s.joins.pending().isEmpty)
        let approved = try #require(await s.joins.poll(id, secret: secret))
        #expect(approved.status == "approved")
        #expect(approved.name == "Test")
        #expect(approved.urls == ["http://192.168.1.2:8484"])
        let token = try #require(approved.token)
        guard case .user("Sam") = await s.auth.caller(token) else { Issue.record("the token isn't Sam's"); return }
        #expect(await s.auth.priority("Sam") == -1)
        // Once.
        #expect(await s.joins.poll(id, secret: secret) == nil)
    }

    @Test func aPollWaitsForTheAnswer() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let reply = try await Self.ask(s, "Sam")
        let id = try #require(reply.id), secret = try #require(reply.secret)
        // The poll's own clock is the test's, which stands still: it waits until it hears.
        async let answer = s.joins.poll(id, secret: secret, wait: 25)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await s.joins.approve(id))
        #expect(await answer?.status == "approved")
    }

    @Test func denied() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let reply = try await Self.ask(s, "Sam")
        let id = try #require(reply.id), secret = try #require(reply.secret)
        #expect(await s.joins.deny(id))
        #expect(await s.joins.poll(id, secret: secret)?.status == "denied")
        #expect(await s.joins.pending().isEmpty)
        #expect(try await !s.joins.approve(id))
        #expect(await !s.auth.nameTaken("Sam"))
        // Turned away isn't banned: they can ask again.
        #expect(try await Self.ask(s, "Sam").status == "waiting")
        // And after an hour the answer's forgotten.
        s.clock.advance(Joins.grace + 1)
        #expect(await s.joins.poll(id, secret: secret) == nil)
    }

    @Test func expires() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let reply = try await Self.ask(s, "Sam")
        let id = try #require(reply.id), secret = try #require(reply.secret)
        s.clock.advance(Joins.life + 1)
        #expect(await s.joins.poll(id, secret: secret)?.status == "expired")
        #expect(await s.joins.pending().isEmpty)
        #expect(try await !s.joins.approve(id))
        // A lapsed request holds no name.
        #expect(try await Self.ask(s, "Sam", device: "Another").status == "waiting")
        s.clock.advance(Joins.grace)
        #expect(await s.joins.poll(id, secret: secret) == nil)
    }

    /// Let in, but the phone never came for its token: it's unpaired again, not left lying in a file.
    @Test func anUncollectedTokenIsRevoked() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let reply = try await Self.ask(s, "Sam")
        let id = try #require(reply.id), secret = try #require(reply.secret)
        #expect(try await s.joins.approve(id))
        let devices = await s.auth.list()
        #expect(devices.map(\.user) == ["Sam"])
        s.clock.advance(Joins.life + 1)
        #expect(await s.joins.poll(id, secret: secret) == nil)
        #expect(await s.auth.list().isEmpty)
    }

    @Test func cancelling() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let reply = try await Self.ask(s, "Sam")
        let id = try #require(reply.id), secret = try #require(reply.secret)
        #expect(await !s.joins.cancel(id, secret: "wrong"))
        #expect(await s.joins.cancel(id, secret: secret))
        #expect(await s.joins.pending().isEmpty)
        #expect(await s.joins.poll(id, secret: secret) == nil)
    }

    @Test func rateLimits() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        for n in 1 ... 5 { #expect(try await Self.ask(s, "Person \(n)").status == "waiting") }
        // Six a minute is one too many, whoever's asking.
        #expect(await Self.status { try await Self.ask(s, "Person 6") } == .tooManyRequests)
        // A minute on: five are waiting, which is as many as may.
        s.clock.advance(61)
        #expect(await Self.status { try await Self.ask(s, "Person 6") } == .tooManyRequests)
        let first = try #require(await s.joins.pending().first)
        #expect(await s.joins.deny(first.id))
        #expect(try await Self.ask(s, "Person 6").status == "waiting")
    }

    @Test func requestsSurviveARestart() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let reply = try await Self.ask(s, "Sam")
        let again = Joins(config: s.config, auth: s.auth, notifier: nil, now: { s.clock.now })
        #expect(await again.pending().map(\.user) == ["Sam"])
        #expect(try await again.approve(reply.id!))
        #expect(await again.poll(reply.id!, secret: reply.secret!)?.status == "approved")
    }

    // MARK: Over HTTP

    /// Every route, as `memusic serve` has them.
    static func app(_ s: Server) -> some ApplicationProtocol {
        let searches = Searches(sources: [])
        let pipeline = Pipeline(config: s.config, auth: s.auth, sources: [])
        let router = MemusicServer.routes(
            config: s.config, auth: s.auth, sources: [], searches: searches, pipeline: pipeline,
            importer: Importer(config: s.config, auth: s.auth, searches: searches, pipeline: pipeline),
            upgrader: Upgrader(config: s.config, auth: s.auth, searches: searches, pipeline: pipeline),
            catalog: Catalog(config: s.config, shelf: pipeline.shelf), backups: Backups(config: s.config),
            trash: Trash(config: s.config), joins: s.joins)
        return Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)))
    }

    static func json(_ value: some Encodable) -> ByteBuffer { ByteBuffer(data: try! JSONEncoder().encode(value)) }

    static func decode<T: Decodable>(_: T.Type, _ response: TestResponse) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(buffer: response.body))
    }

    static func bearer(_ token: String) -> HTTPFields { [.authorization: "Bearer \(token)", .contentType: "application/json"] }

    /// Someone who joined has no more say than anyone invited: none over the server.
    @Test func aJoinerCantRunTheServer() async throws {
        let s = try Self.server(Self.open)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let token = try #require(try await Self.ask(s, "Sam").token)
        try await Self.app(s).test(.router) { client async throws in
            for path in ["/v1/admin/users", "/v1/admin/devices", "/v1/admin/backups"] {
                #expect(try await client.execute(uri: path, method: .get, headers: Self.bearer(token)).status == .forbidden, "\(path)")
            }
            let pair = try await client.execute(uri: "/v1/admin/pair", method: .post, headers: Self.bearer(token), body: Self.json(["user": "Sam"]))
            #expect(pair.status == .forbidden)
            let invite = try await client.execute(uri: "/v1/invites", method: .post, headers: Self.bearer(token),
                                                  body: Self.json(InviteRequest(user: "Kim")))
            #expect(invite.status == .forbidden)
            #expect(try await client.execute(uri: "/v1/joins", method: .get, headers: Self.bearer(token)).status == .forbidden)
            #expect(try await client.execute(uri: "/v1/joins/x/approve", method: .post, headers: Self.bearer(token)).status == .forbidden)
            // What everyone paired gets, they get.
            let info = try await client.decode(ServerInfo.self, uri: "/v1/info", method: .get, headers: Self.bearer(token))
            #expect(info.owner == false)
            #expect(info.join == nil)
            // The owner's command line can.
            #expect(try await client.execute(uri: "/v1/joins", method: .get, headers: Self.bearer(s.auth.adminToken)).status == .ok)
        }
    }

    /// The route audit, where it matters: the owner's imports, upgrades and trash aren't a joiner's to see or touch.
    @Test func aJoinerSeesOnlyTheirOwn() async throws {
        let s = try Self.server(Self.open)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let token = try #require(try await Self.ask(s, "Sam").token)
        let owner = await s.auth.owner
        let searches = Searches(sources: [])
        let pipeline = Pipeline(config: s.config, auth: s.auth, sources: [])
        let importer = Importer(config: s.config, auth: s.auth, searches: searches, pipeline: pipeline)
        let upgrader = Upgrader(config: s.config, auth: s.auth, searches: searches, pipeline: pipeline)
        let trash = Trash(config: s.config)
        let imported = await importer.add(ImportRequest(playlist: "Mine", quality: .efficient, tracks: [
            ImportTrack(title: "Song", artist: "Band", album: nil, seconds: nil, isrc: nil),
        ]), user: owner)
        _ = await upgrader.add(UpgradeRequest(quality: .efficient, albums: [UpgradeWanted(key: "a/b", title: "Record", artist: "Band", tracks: 9)]),
                               user: owner)
        let thrown = await trash.keep(playlist: "Mine", user: owner, records: [])
        let router = MemusicServer.routes(
            config: s.config, auth: s.auth, sources: [], searches: searches, pipeline: pipeline, importer: importer,
            upgrader: upgrader, catalog: Catalog(config: s.config, shelf: pipeline.shelf), backups: Backups(config: s.config),
            trash: trash, joins: s.joins)
        let app = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)))
        try await app.test(.router) { client async throws in
            let mine = Self.bearer(token)
            #expect(try await client.decode([ImportStatus].self, uri: "/v1/imports", method: .get, headers: mine).isEmpty)
            #expect(try await client.execute(uri: "/v1/imports/\(imported.id)", method: .get, headers: mine).status == .notFound)
            #expect(try await client.execute(uri: "/v1/imports/\(imported.id)", method: .delete, headers: mine).status == .notFound)
            #expect(try await client.decode([UpgradeStatus].self, uri: "/v1/upgrades", method: .get, headers: mine).isEmpty)
            #expect(try await client.execute(uri: "/v1/upgrades?key=a/b", method: .delete, headers: mine).status == .notFound)
            #expect(try await client.execute(uri: "/v1/catalog/restore/\(thrown)", method: .post, headers: mine).status == .notFound)
            #expect(try await client.decode([Job].self, uri: "/v1/jobs", method: .get, headers: mine).isEmpty)
            #expect(try await client.decode([InboxItem].self, uri: "/v1/inbox", method: .get, headers: mine).isEmpty)
            #expect(try await client.decode([BackupSummary].self, uri: "/v1/backups", method: .get, headers: mine).isEmpty)
            // The owner's are all still there.
            let admin = Self.bearer(s.auth.adminToken)
            #expect(try await client.decode([ImportStatus].self, uri: "/v1/imports", method: .get, headers: admin).count == 1)
            #expect(try await client.decode([UpgradeStatus].self, uri: "/v1/upgrades", method: .get, headers: admin).count == 1)
        }
    }

    /// Without a connection address (the router's test harness has none), nobody's local.
    @Test func noAddressNoJoining() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        try await Self.app(s).test(.router) { client async throws in
            let reply = try await client.execute(uri: "/v1/join", method: .post, headers: [.contentType: "application/json"],
                                                 body: Self.json(JoinRequest(user: "Sam", device: "iPhone")))
            #expect(reply.status == .forbidden)
            let info = try await client.decode(ServerInfo.self, uri: "/v1/info", method: .get)
            #expect(info.join == nil)
        }
    }

    /// The whole thing over a real connection from this machine (loopback is local): the address comes from the
    /// socket, through MemusicRequestContext.
    @Test func overARealConnection() async throws {
        let s = try Self.server(Self.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        try await Self.app(s).test(.live) { client async throws in
            let info = try await client.decode(ServerInfo.self, uri: "/v1/info", method: .get)
            #expect(info.join == "ask")
            let json: HTTPFields = [.contentType: "application/json"]
            let body = Self.json(JoinRequest(user: "Sam", device: "Sam's iPhone"))
            var proxied = json
            proxied[.init("X-Forwarded-For")!] = "203.0.113.9"
            #expect(try await client.execute(uri: "/v1/join", method: .post, headers: proxied, body: body).status == .forbidden)

            let asked = try await client.execute(uri: "/v1/join", method: .post, headers: json, body: body)
            #expect(asked.status == .ok)
            let reply = try Self.decode(JoinReply.self, asked)
            #expect(reply.status == "waiting")
            let id = try #require(reply.id), secret = try #require(reply.secret)
            #expect(try await client.decode(JoinReply.self, uri: "/v1/join/\(id)?secret=\(secret)", method: .get).status == "waiting")

            let pending = try await client.decode([JoinPending].self, uri: "/v1/joins", method: .get, headers: Self.bearer(s.auth.adminToken))
            #expect(pending.map(\.user) == ["Sam"])
            #expect(["127.0.0.1", "::1"].contains(pending.first?.address ?? ""))
            #expect(try await client.execute(uri: "/v1/joins/\(id)/approve", method: .post, headers: Self.bearer(s.auth.adminToken)).status == .noContent)

            let approved = try await client.decode(JoinReply.self, uri: "/v1/join/\(id)?secret=\(secret)&wait=5", method: .get)
            #expect(approved.status == "approved")
            let token = try #require(approved.token)
            #expect(try await client.execute(uri: "/v1/join/\(id)?secret=\(secret)", method: .get).status == .notFound)
            let mine = try await client.decode(ServerInfo.self, uri: "/v1/info", method: .get, headers: Self.bearer(token))
            #expect(mine.owner == false)
        }
    }
}

extension TestClientProtocol {
    /// A GET, its JSON read as `T`.
    func decode<T: Decodable>(_: T.Type, uri: String, method: HTTPRequest.Method, headers: HTTPFields = [:]) async throws -> T {
        try JoinTests.decode(T.self, try await execute(uri: uri, method: method, headers: headers))
    }
}
