import Foundation
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// The owner's server page (/v1/owner/…): everyone and their phones, joining, everyone's requests. The owner's phones
/// and the command line only; nobody else gets in.
@Suite struct OwnerTests {
    typealias Server = JoinTests.Server

    /// A phone of the owner's, paired the usual way.
    static func ownerPhone(_ s: Server) async throws -> String {
        let code = try await s.auth.newCode(urls: [], user: nil, priority: nil, days: nil)
        return try await s.auth.pair(code: code.code, device: "Owner's iPhone", from: nil)
    }

    static func invited(_ s: Server, _ name: String) async throws -> String {
        let code = try await s.auth.newCode(urls: [], user: name, priority: nil, days: 7)
        return try await s.auth.pair(code: code.code, device: "iPhone", from: nil)
    }

    static let json: HTTPFields = [.contentType: "application/json"]

    static func bearer(_ token: String) -> HTTPFields { JoinTests.bearer(token) }

    @Test func nobodyButTheOwnerGetsIn() async throws {
        let s = try JoinTests.server(JoinTests.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let friend = try await Self.invited(s, "Ola")
        try await JoinTests.app(s).test(.router) { client async throws in
            let theirs = Self.bearer(friend)
            for (method, path) in [(HTTPRequest.Method.get, "/v1/owner/users"), (.delete, "/v1/owner/users/owner"),
                                   (.delete, "/v1/owner/devices/abc"), (.get, "/v1/owner/jobs"), (.delete, "/v1/owner/jobs/x"),
                                   (.get, "/v1/owner/imports"), (.get, "/v1/owner/join")] {
                #expect(try await client.execute(uri: path, method: method, headers: theirs).status == .forbidden, "\(path)")
            }
            let priority = try await client.execute(uri: "/v1/owner/users/Ola", method: .put, headers: theirs,
                                                    body: JoinTests.json(PriorityChange(priority: 50)))
            #expect(priority.status == .forbidden)
            let join = try await client.execute(uri: "/v1/owner/join", method: .put, headers: theirs, body: JoinTests.json(["mode": "open"]))
            #expect(join.status == .forbidden)
            #expect(try await client.execute(uri: "/v1/owner/users", method: .get).status == .unauthorized)
        }
        #expect(await s.auth.priority("Ola") == 0)
    }

    @Test func everyoneAndTheirPhones() async throws {
        let s = try JoinTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let mine = try await Self.ownerPhone(s)
        _ = try await Self.invited(s, "Ola")
        _ = try await Self.invited(s, "Ola Nordmann")
        try await JoinTests.app(s).test(.router) { client async throws in
            let users = try await client.decode([ServerUser].self, uri: "/v1/owner/users", method: .get, headers: Self.bearer(mine))
            #expect(users.map(\.name) == ["owner", "Ola", "Ola Nordmann"])
            #expect(users[0].owner)
            #expect(users[0].devices.map(\.current) == [true])
            #expect(users[1].devices.map(\.current) == [false])
            // A device's id is never its token.
            #expect(!users.flatMap(\.devices).contains { $0.id == mine })

            let up = try await client.execute(uri: "/v1/owner/users/Ola", method: .put, headers: Self.bearer(mine),
                                              body: JoinTests.json(PriorityChange(priority: 5)))
            #expect(up.status == .noContent)
            let silly = try await client.execute(uri: "/v1/owner/users/Ola", method: .put, headers: Self.bearer(mine),
                                                 body: JoinTests.json(PriorityChange(priority: 1000)))
            #expect(silly.status == .badRequest)
            // A name with a space in it, as the app and the command line send it.
            #expect(try await client.execute(uri: "/v1/owner/users/Nobody%20Here", method: .put, headers: Self.bearer(mine),
                                             body: JoinTests.json(PriorityChange(priority: 1))).status == .notFound)
            #expect(try await client.execute(uri: "/v1/owner/users/Ola%20Nordmann", method: .put, headers: Self.bearer(mine),
                                             body: JoinTests.json(PriorityChange(priority: 3))).status == .noContent)
            #expect(try await client.execute(uri: "/v1/admin/users/Ola%20Nordmann", method: .put, headers: Self.bearer(s.auth.adminToken),
                                             body: JoinTests.json(PriorityChange(priority: 4))).status == .noContent)
            #expect(try await client.execute(uri: "/v1/owner/users/Ola%20Nordmann", method: .delete, headers: Self.bearer(mine)).status == .noContent)
        }
        #expect(await s.auth.priority("Ola") == 5)
    }

    @Test func unpairingOnePhone() async throws {
        let s = try JoinTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let mine = try await Self.ownerPhone(s)
        let theirs = try await Self.invited(s, "Ola")
        let id = try #require(await s.auth.ownerUsers(current: mine).first { $0.name == "Ola" }?.devices.first?.id)
        try await JoinTests.app(s).test(.router) { client async throws in
            #expect(try await client.execute(uri: "/v1/owner/devices/\(id)", method: .delete, headers: Self.bearer(mine)).status == .noContent)
            #expect(try await client.execute(uri: "/v1/owner/devices/\(id)", method: .delete, headers: Self.bearer(mine)).status == .notFound)
            #expect(try await client.execute(uri: "/v1/jobs", method: .get, headers: Self.bearer(theirs)).status == .unauthorized)
        }
    }

    /// Leaving from one's own phone: off the server with everything kept about them, and nobody else's touched. The owner can't.
    @Test func leavingForGood() async throws {
        let s = try JoinTests.server(JoinTests.open)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let mine = try await Self.ownerPhone(s)
        let theirs = try await Self.invited(s, "Ola"), tablet = try await Self.invited(s, "Ola"), other = try await Self.invited(s, "Kari")
        await s.auth.setNtfy("Ola", "https://ntfy.sh/ola")
        func kept(_ name: String) -> URL { s.config.music.appending(path: "backups/\(name)/phones/a.json") }
        for name in ["Ola", "Kari"] {
            try FileManager.default.createDirectory(at: kept(name).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: kept(name))
        }
        let song = s.config.music.appending(path: "users/Ola/Album/song.flac")
        try FileManager.default.createDirectory(at: song.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("music".utf8).write(to: song)
        try await JoinTests.app(s).test(.router) { client async throws in
            #expect(try await client.execute(uri: "/v1/me", method: .delete).status == .unauthorized)
            #expect(try await client.execute(uri: "/v1/me", method: .delete, headers: Self.bearer(mine)).status == .badRequest)
            #expect(try await client.execute(uri: "/v1/me", method: .delete, headers: Self.bearer(s.auth.adminToken)).status == .badRequest)
            #expect(try await client.execute(uri: "/v1/me", method: .delete, headers: Self.bearer(theirs)).status == .noContent)
            for token in [theirs, tablet] {
                #expect(try await client.execute(uri: "/v1/jobs", method: .get, headers: Self.bearer(token)).status == .unauthorized)
            }
            #expect(try await client.execute(uri: "/v1/jobs", method: .get, headers: Self.bearer(other)).status == .ok)
        }
        #expect(await s.auth.ownerUsers(current: nil).map(\.name) == ["owner", "Kari"])
        #expect(await s.auth.ntfy("Ola") == nil)
        #expect(!FileManager.default.fileExists(atPath: kept("Ola").path))
        #expect(FileManager.default.fileExists(atPath: kept("Kari").path))
        #expect(FileManager.default.fileExists(atPath: song.path))
        // Nobody else gets what's filed under it.
        #expect(await JoinTests.status { try await JoinTests.ask(s, "ola") } == .conflict)
    }

    /// Removed: their phones stop working and they're off the list, but the name stays taken, so nobody joining gets
    /// what they left behind. Inviting the name again brings them back.
    @Test func removingSomeone() async throws {
        let s = try JoinTests.server(JoinTests.open)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let mine = try await Self.ownerPhone(s)
        let theirs = try await Self.invited(s, "Ola")
        try await JoinTests.app(s).test(.router) { client async throws in
            #expect(try await client.execute(uri: "/v1/owner/users/owner", method: .delete, headers: Self.bearer(mine)).status == .badRequest)
            #expect(try await client.execute(uri: "/v1/owner/users/Ola", method: .delete, headers: Self.bearer(mine)).status == .noContent)
            #expect(try await client.execute(uri: "/v1/owner/users/Ola", method: .delete, headers: Self.bearer(mine)).status == .notFound)
            #expect(try await client.execute(uri: "/v1/jobs", method: .get, headers: Self.bearer(theirs)).status == .unauthorized)
            let users = try await client.decode([ServerUser].self, uri: "/v1/owner/users", method: .get, headers: Self.bearer(mine))
            #expect(users.map(\.name) == ["owner"])
        }
        #expect(await JoinTests.status { try await JoinTests.ask(s, "ola") } == .conflict)
        // Invited again: back, with a phone that works.
        let again = try await Self.invited(s, "Ola")
        guard case .user("Ola") = await s.auth.caller(again) else { Issue.record("Ola isn't back"); return }
        #expect(await s.auth.userList().map(\.name).contains("Ola"))
    }

    @Test func joiningSetFromThePhone() async throws {
        // MEMUSIC_PUBLIC=5: a reverse proxy reaches it from the internet, so open comes to ask.
        let s = try JoinTests.server(["MEMUSIC_PUBLIC": "5"])
        defer { try? FileManager.default.removeItem(at: s.root) }
        let mine = try await Self.ownerPhone(s)
        try await JoinTests.app(s).test(.router) { client async throws in
            let start = try await client.decode(JoinSetting.self, uri: "/v1/owner/join", method: .get, headers: Self.bearer(mine))
            #expect(start == JoinSetting(mode: "off", effective: "off", openAllowed: false, fromPhone: false))
            let open = try JoinTests.decode(JoinSetting.self, try await client.execute(uri: "/v1/owner/join", method: .put, headers: Self.bearer(mine),
                                                                                       body: JoinTests.json(["mode": "open"])))
            #expect(open == JoinSetting(mode: "open", effective: "ask", openAllowed: false, fromPhone: true))
            #expect(try await client.execute(uri: "/v1/owner/join", method: .put, headers: Self.bearer(mine),
                                             body: JoinTests.json(["mode": "wide open"])).status == .badRequest)
            let info = try await client.decode(ServerInfo.self, uri: "/v1/info", method: .get, headers: Self.bearer(mine))
            #expect(info.features?.contains("owner") == true)
            #expect(info.features?.contains("join") == true)
        }
        #expect(await s.joins.mode == .ask)
        // Kept on the server: the same after a restart, over MEMUSIC_JOIN (off here).
        let again = Joins(config: s.config, auth: s.auth, notifier: nil)
        #expect(await again.mode == .ask)
        #expect(await again.setting().mode == "open")
        _ = await again.set(.off)
        #expect(await JoinTests.status { try await again.request(JoinRequest(user: "Sam", device: "x"), address: JoinTests.wifi, headers: [:]) } == .forbidden)
    }

    @Test func everyonesRequests() async throws {
        let s = try JoinTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let mine = try await Self.ownerPhone(s)
        let theirs = try await Self.invited(s, "Ola")
        let searches = Searches(sources: [])
        let pipeline = Pipeline(config: s.config, auth: s.auth, sources: [])
        let importer = Importer(config: s.config, auth: s.auth, searches: searches, pipeline: pipeline)
        _ = await importer.add(ImportRequest(playlist: "Ola's", quality: .efficient, tracks: [
            ImportTrack(title: "Song", artist: "Band", album: nil, seconds: nil, isrc: nil),
        ]), user: "Ola")
        let router = MemusicServer.routes(
            config: s.config, auth: s.auth, sources: [], searches: searches, pipeline: pipeline, importer: importer,
            upgrader: Upgrader(config: s.config, auth: s.auth, searches: searches, pipeline: pipeline),
            catalog: Catalog(config: s.config, shelf: pipeline.shelf), backups: Backups(config: s.config),
            trash: Trash(config: s.config), joins: s.joins)
        try await Application(router: router).test(.router) { client async throws in
            let all = try await client.decode([ImportStatus].self, uri: "/v1/owner/imports", method: .get, headers: Self.bearer(mine))
            #expect(all.map(\.playlist) == ["Ola's"])
            #expect(all.first?.user == "Ola")
            // Their own list doesn't say whose: it's theirs.
            let own = try await client.decode([ImportStatus].self, uri: "/v1/imports", method: .get, headers: Self.bearer(theirs))
            #expect(own.first?.user == nil)
            #expect(try await client.decode([Job].self, uri: "/v1/owner/jobs", method: .get, headers: Self.bearer(mine)).isEmpty)
            #expect(try await client.execute(uri: "/v1/owner/jobs/nope", method: .delete, headers: Self.bearer(mine)).status == .notFound)
        }
    }
}
