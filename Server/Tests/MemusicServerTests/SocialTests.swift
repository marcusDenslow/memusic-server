import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import NIOEmbedded
@testable import MemusicServer
import MeMusicCore
import Testing

/// The people on the server, to each other: nothing of anyone's shows until both are in and share it, what's switched
/// off is deleted, and nobody can delete what a friend shares.
@Suite struct SocialTests {
    /// A clock the test moves along. It starts a day from now, so whatever a test files came before what it plays.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = (Date().timeIntervalSince1970 + 86400).rounded()
        var now: Double { lock.withLock { t } }
        func advance(_ seconds: Double) { lock.withLock { t += seconds } }
    }

    /// A whole server in a temporary folder, with its owner, Ola and Kim, each with a phone.
    struct World {
        let config: ServerConfig
        let auth: Auth
        let pipeline: Pipeline
        let importer: Importer
        let catalog: Catalog
        let trash: Trash
        let social: Social
        let clock: Clock
        let root: URL
        let tokens: [String: String]

        var ola: URL { config.music.appending(path: "users/Ola") }
        var kim: URL { config.music.appending(path: "users/Kim") }
        /// The server's own music folder (MEMUSIC_LIBRARY_PATHS).
        var mounted: URL { root.appending(path: "mounted") }
    }

    /// One person's phone, over HTTP.
    struct Phone {
        let client: any TestClientProtocol
        let token: String

        func send(_ method: HTTPRequest.Method, _ path: String, _ body: (any Encodable)? = nil) async throws -> TestResponse {
            try await client.execute(uri: "/v1/" + path, method: method, headers: JoinTests.bearer(token), body: try body.map { ByteBuffer(data: try JSONEncoder().encode($0)) })
        }

        func status(_ method: HTTPRequest.Method, _ path: String, _ body: (any Encodable)? = nil) async throws -> HTTPResponse.Status {
            try await send(method, path, body).status
        }

        func get<T: Decodable>(_: T.Type, _ path: String) async throws -> T { try JoinTests.decode(T.self, try await send(.get, path)) }

        func social() async throws -> SocialOverview { try await get(SocialOverview.self, "social") }
        func albums() async throws -> [CatalogAlbum] { try await get([CatalogAlbum].self, "catalog") }
        func album(_ title: String) async throws -> CatalogAlbum? { try await albums().first { $0.title == title } }
        func tracks(_ album: String) async throws -> [CatalogTrack] { try await get(CatalogAlbumDetail.self, "catalog/albums/\(album)").tracks }

        @discardableResult
        func share(activity: Bool = false, music: Bool = false, requests: Bool = false, paused: Bool = false, hidden: [String] = []) async throws -> SocialOverview {
            try JoinTests.decode(SocialOverview.self, try await send(.put, "social/settings", SocialSettings(
                on: true, activity: activity, music: music, requests: requests, paused: paused, hidden: hidden)))
        }

        func listen(_ state: String, _ title: String, artist: String? = "Band", seconds: Double? = 200, at: Double, track: String? = nil) async throws {
            #expect(try await status(.post, "social/listens", SocialListen(state: state, title: title, artist: artist, album: nil, seconds: seconds,
                                                                          at: at, track: track)) == .noContent)
        }

        func played(_ title: String, artist: String? = "Band", at: Double, track: String? = nil) async throws {
            try await listen(SocialListen.played, title, artist: artist, at: at, track: track)
        }

        func recent(of name: String) async throws -> [String]? { try await social().people.first { $0.name == name }?.recent?.map(\.title) }
    }

    /// `files`: puts music in place. `jobs`: requests as they'd be in jobs.json.
    static func world(jobs: [Pipeline.Record] = [], files: (World) throws -> Void = { _ in }) async throws -> World {
        let root = FileManager.default.temporaryDirectory.appending(path: "social-\(UUID().uuidString)")
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.appending(path: "data").path, "MEMUSIC_MUSIC": root.appending(path: "music").path,
                                                   "MEMUSIC_LIBRARY_PATHS": root.appending(path: "mounted").path, "MEMUSIC_NAME": "Test",
                                                   "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        JSONFile(url: config.data.appending(path: "jobs.json")).save(jobs)
        let auth = try Auth(config: config)
        var tokens = ["owner": try await auth.pair(code: try await auth.newCode(urls: [], user: nil, priority: nil, days: nil).code, device: "iPhone", from: nil)]
        for name in ["Ola", "Kim"] {
            tokens[name] = try await auth.pair(code: try await auth.newCode(urls: [], user: name, priority: nil, days: 7).code, device: "iPhone", from: nil)
        }
        let pipeline = Pipeline(config: config, auth: auth, sources: [])
        let clock = Clock()
        let social = Social(config: config, auth: auth, now: { clock.now })
        await auth.whenRemoved { await social.forget($0) }
        let world = World(config: config, auth: auth, pipeline: pipeline,
                          importer: Importer(config: config, auth: auth, searches: Searches(sources: []), pipeline: pipeline),
                          catalog: Catalog(config: config, shelf: pipeline.shelf, provenance: pipeline.provenance), trash: Trash(config: config),
                          social: social, clock: clock, root: root, tokens: tokens)
        try files(world)
        return world
    }

    /// Runs `body` with the owner's phone, Ola's and Kim's, then clears the server away.
    static func phones(_ w: World, _ body: @escaping @Sendable (_ owner: Phone, _ ola: Phone, _ kim: Phone) async throws -> Void) async throws {
        defer { try? FileManager.default.removeItem(at: w.root) }
        let searches = Searches(sources: [])
        let router = MemusicServer.routes(
            config: w.config, auth: w.auth, sources: [], searches: searches, pipeline: w.pipeline, importer: w.importer,
            upgrader: Upgrader(config: w.config, auth: w.auth, searches: searches, pipeline: w.pipeline), catalog: w.catalog,
            backups: Backups(config: w.config), trash: w.trash,
            joins: Joins(config: w.config, auth: w.auth, notifier: nil), social: w.social)
        try await Application(router: router).test(.router) { client async throws in
            func phone(_ name: String) -> Phone { Phone(client: client, token: w.tokens[name]!) }
            try await body(phone("owner"), phone("Ola"), phone("Kim"))
        }
    }

    /// A FLAC as far as its tags go (which is all the catalogue reads), with a picture in it.
    static func song(_ url: URL, _ title: String, artist: String = "Band", album: String? = nil, seconds: Int = 200, daysAgo: Double = 0) throws {
        func be(_ n: Int, _ bytes: Int) -> [UInt8] { (0 ..< bytes).reversed().map { UInt8(n >> ($0 * 8) & 0xFF) } }
        func le(_ n: Int) -> [UInt8] { be(n, 4).reversed() }
        let rate = 44100
        var info = be(4096, 2) + be(4096, 2) + be(0, 6)
        info += [UInt8(rate >> 12), UInt8(rate >> 4 & 0xFF), UInt8(rate & 0xF) << 4 | 1 << 1, 15 << 4] + be(rate * seconds, 4) + be(0, 16)
        let tags = ["TITLE=\(title)", "ARTIST=\(artist)"] + (album.map { ["ALBUM=\($0)"] } ?? [])
        let comments = le(0) + le(tags.count) + tags.flatMap { le($0.utf8.count) + Array($0.utf8) }
        let image: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0]
        let picture = be(3, 4) + be(0, 4) + be(0, 4) + be(0, 16) + be(image.count, 4) + image
        let blocks = [0] + be(info.count, 3) + info + [4] + be(comments.count, 3) + comments + [0x80 | 6] + be(picture.count, 3) + picture
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(Array("fLaC".utf8) + blocks).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -daysAgo * 86400)], ofItemAtPath: url.path)
    }

    /// An album's folder: its songs and a cover.
    static func album(_ folder: URL, _ songs: [String], artist: String = "Band", daysAgo: Double = 0) throws {
        let title = folder.lastPathComponent.components(separatedBy: " - ").last!
        for (n, name) in songs.enumerated() {
            try song(folder.appending(path: "0\(n + 1) - \(name).flac"), name, artist: artist, album: title, daysAgo: daysAgo)
        }
        try Data([0xFF, 0xD8]).write(to: folder.appending(path: "cover.jpg"))
    }

    /// A request in jobs.json, whose copy says a lot that's nobody else's business.
    static func job(_ id: String, _ user: String, _ title: String, _ state: Job.State = .queued, importID: String? = nil, replaces: String? = nil, stream: Bool = false,
                    created: Double = 1000, item: InboxItem? = nil) throws -> Pipeline.Record {
        var candidate = Candidate(id: "c-secret", source: "secret-source", kind: .album, title: title, artist: "Band", files: 9, bytes: 123_456_789,
                                  seconds: 1800, format: "FLAC", bitDepth: 24, sampleRate: 96000, bitrate: nil, tier: 0, flags: [],
                                  availability: .init(freeSlot: true, queue: 0, speed: 0))
        candidate.context = "secret-folder"
        var job = Job(id: id, candidate: candidate, playlist: "secret-playlist", state: state, progress: 0.4, reason: "secret-reason", created: created)
        job.user = user
        job.importID = importID
        job.replaces = replaces
        if stream { job.stream = true }
        return Pipeline.Record(job: job, offer: try Offer(candidate: candidate, payload: "secret-payload"), alternates: [], item: item)
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: Off, and in

    @Test func offForEveryoneUntilTheySaySo() async throws {
        let w = try await Self.world(jobs: [Self.job("j1", "owner", "Wanted"), Self.job("j2", "Ola", "Hers")]) { w in
            try Self.album(w.ola.appending(path: "Band - Hers"), ["One"])
            try Self.album(w.config.library.appending(path: "Band - Shared"), ["Two"])
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            #expect(try await ola.get(ServerInfo.self, "info").features?.contains("social") == true)
            // The owner shares all there is; Ola and Kim have done nothing.
            try await owner.share(activity: true, music: true, requests: true)
            try await owner.played("Two", at: w.clock.now)
            let shared = try #require(try await owner.album("Shared"))
            #expect(try await owner.status(.put, "social/pick", PickRequest(album: shared.id)) == .noContent)

            #expect(try await ola.social() == SocialOverview(me: "Ola", settings: SocialSettings()))
            #expect(try await ola.album("Shared")?.brought == nil)
            #expect(try await owner.social().people.isEmpty)
            #expect(try await owner.social().requests.map(\.id) == ["j1"])
            #expect(try await owner.album("Hers") == nil)
            // Her phone may say what it likes: it's dropped, and none of it is there when she does turn it on.
            try await ola.played("One", at: w.clock.now)
            try await ola.listen(SocialListen.playing, "One", at: w.clock.now)
            for refused in [try await ola.send(.put, "social/pick", PickRequest(album: shared.id)), try await ola.send(.delete, "social/pick"),
                            try await ola.send(.put, "social/requests/j1/vote"), try await ola.send(.delete, "social/requests/j1/vote")] {
                #expect(refused.status == .forbidden)
                #expect(String(buffer: refused.body).contains("You aren't sharing"))
            }
            try await ola.share(activity: true)
            #expect(try await owner.recent(of: "Ola") == [])
            #expect(try await owner.social().people.first?.playing == nil)
            #expect(try await kim.social().people.isEmpty)
        }
    }

    @Test func eachSwitchSharesItsOwnThing() async throws {
        let w = try await Self.world(jobs: [Self.job("j1", "Ola", "Hers")]) { w in
            try Self.album(w.ola.appending(path: "Band - Hers"), ["One"])
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            try await owner.share()
            // In, and nothing more: her name, and that she doesn't tell what she plays.
            try await ola.share()
            try await ola.played("One", at: w.clock.now)
            #expect(try await owner.social().people == [SocialPerson(name: "Ola")])
            #expect(try await owner.social().requests.isEmpty)
            #expect(try await owner.album("Hers") == nil)

            try await ola.share(activity: true)
            try await ola.played("One", at: w.clock.now)
            #expect(try await owner.recent(of: "Ola") == ["One"])
            #expect(try await owner.album("Hers") == nil)
            try await ola.share(requests: true)
            #expect(try await owner.social().people == [SocialPerson(name: "Ola")])
            #expect(try await owner.social().requests.map(\.title) == ["Hers"])
            try await ola.share(music: true)
            #expect(try await owner.social().requests.isEmpty)
            #expect(try await owner.album("Hers")?.brought?.user == "Ola")
            // She sees them as they see her: in, sharing nothing.
            #expect(try await ola.social().people == [SocialPerson(name: "owner")])
            // A to Z.
            try await kim.share()
            #expect(try await owner.social().people.map(\.name) == ["Kim", "Ola"])
        }
    }

    @Test func aTokenIsNeeded() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, _, _ async throws in
            let settings = SocialSettings(on: true)
            for stranger in [Phone(client: owner.client, token: ""), Phone(client: owner.client, token: "wrong")] {
                #expect(try await stranger.status(.get, "social") == .unauthorized)
                #expect(try await stranger.status(.put, "social/settings", settings) == .unauthorized)
                #expect(try await stranger.status(.post, "social/listens", SocialListen(state: "played", title: "x", artist: nil, album: nil, seconds: nil, at: 0)) == .unauthorized)
                #expect(try await stranger.status(.put, "social/pick", PickRequest(album: "a")) == .unauthorized)
                #expect(try await stranger.status(.put, "social/requests/j1/vote") == .unauthorized)
            }
            // The server's own command line is the owner here too.
            let admin = Phone(client: owner.client, token: w.auth.adminToken)
            #expect(try await admin.share().me == "owner")
            #expect(try await owner.social().settings.on)
        }
    }

    // MARK: Hiding

    @Test func hidingGoesBothWays() async throws {
        let w = try await Self.world(jobs: [Self.job("j1", "owner", "Wanted"), Self.job("j2", "Ola", "Hers")]) { w in
            try Self.album(w.ola.appending(path: "Band - Hers"), ["One"])
            try Self.album(w.config.library.appending(path: "Band - Shared"), ["Two"])
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            for phone in [owner, ola, kim] { try await phone.share(activity: true, music: true, requests: true) }
            for phone in [owner, ola] {
                try await phone.played("One", at: w.clock.now)
                #expect(try await phone.status(.put, "social/pick", PickRequest(album: try await phone.album("Shared")!.id)) == .noContent)
            }
            #expect(try await ola.status(.put, "social/requests/j1/vote") == .noContent)
            #expect(try await owner.get(Job.self, "jobs/j1").votes == 1)
            #expect(try await owner.social().people.map(\.name) == ["Kim", "Ola"])

            // The owner hides Ola: neither has anything of the other left.
            try await owner.share(activity: true, music: true, requests: true, hidden: ["Ola"])
            let mine = try await owner.social(), hers = try await ola.social()
            #expect(mine.people.map(\.name) == ["Kim"])
            #expect(mine.picks.map(\.user) == ["owner"])
            #expect(mine.requests.map(\.id) == ["j1"])
            #expect(mine.requests.first?.votes == 0)
            #expect(try await owner.get(Job.self, "jobs/j1").votes == nil)
            #expect(try await owner.album("Hers") == nil)
            #expect(hers.people.map(\.name) == ["Kim"])
            #expect(hers.picks.map(\.user) == ["Ola"])
            #expect(hers.requests.map(\.id) == ["j2"])
            #expect(try await ola.album("Shared")?.brought == nil) // the library stays; whose it is doesn't show
            // Nothing says she's hidden: a request of his looks like one that isn't there.
            let hidden = try await ola.send(.put, "social/requests/j1/vote"), nothing = try await ola.send(.put, "social/requests/nope/vote")
            #expect(hidden.status == .notFound)
            #expect(hidden.status == nothing.status && hidden.body == nothing.body)
            #expect(hers.settings.hidden.isEmpty)
            // Kim sees them both.
            #expect(try await kim.social().people.map(\.name) == ["Ola", "owner"])
        }
    }

    @Test func hiddenNamesAreKeptAsGiven() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { _, ola, _ async throws in
            // Somebody who's there and somebody who isn't come back the same.
            let long = String(repeating: "x", count: 60)
            let some = try await ola.share(hidden: [" Kim ", "Nobody Here", "Kim", "", "  ", "Ola", long])
            #expect(some.settings.hidden == ["Kim", "Nobody Here", String(long.prefix(40))])
            let many = try await ola.share(hidden: (1 ... 300).map { "Person \($0)" })
            #expect(many.settings.hidden.count == 100)
            // As long as a name can be, accents and all: cut any shorter it would hide nobody.
            let accents = "A" + String(repeating: "\u{34F}", count: 481) + "nna"
            #expect(try await ola.share(hidden: [accents]).settings.hidden == [accents])
        }
    }

    // MARK: Switching off

    @Test func whatsSwitchedOffIsDeleted() async throws {
        let w = try await Self.world(jobs: [Self.job("j1", "owner", "Wanted"), Self.job("j2", "Ola", "Hers")]) { w in
            try Self.album(w.config.library.appending(path: "Band - Shared"), ["Two"])
        }
        try await Self.phones(w) { owner, ola, _ async throws in
            func everything() async throws { try await ola.share(activity: true, requests: true, hidden: ["Kim"]) }
            func listeners() async throws -> Int? { try await owner.get(CatalogAlbumDetail.self, "catalog/albums/\(owner.album("Shared")!.id)").album.brought?.listeners }
            try await owner.share(activity: true, music: true, requests: true)
            try await everything()
            func play() async throws {
                try await ola.played("Two", at: w.clock.now)
                try await ola.listen(SocialListen.playing, "Two", at: w.clock.now)
            }
            try await play()
            #expect(try await ola.status(.put, "social/pick", PickRequest(album: try await ola.album("Shared")!.id)) == .noContent)
            #expect(try await ola.status(.put, "social/requests/j1/vote") == .noContent)
            #expect(try await owner.status(.put, "social/requests/j2/vote") == .noContent)
            #expect(try await listeners() == 1)

            // Plays off: gone, with her mark on the album; the pick and the +1s stay.
            try await ola.share(requests: true, hidden: ["Kim"])
            #expect(try await listeners() == 0)
            w.clock.advance(60)
            try await everything()
            #expect(try await owner.social().people == [SocialPerson(name: "Ola", recent: [])])
            #expect(try await listeners() == 0)
            #expect(try await owner.social().picks.map(\.user) == ["Ola"])
            #expect(try await owner.social().requests.first { $0.id == "j1" }?.voters == ["Ola"])

            // Requests off: the +1s on hers are gone, the one she gave stays.
            #expect(try await ola.get(Job.self, "jobs/j2").votes == 1)
            try await ola.share(activity: true, hidden: ["Kim"])
            try await everything()
            #expect(try await ola.get(Job.self, "jobs/j2").votes == nil)
            #expect(try await owner.get(Job.self, "jobs/j1").votes == 1)

            // Out altogether: all of it, but not what she had set.
            try await play()
            #expect(try await owner.status(.put, "social/requests/j2/vote") == .noContent)
            let out = try JoinTests.decode(SocialOverview.self, try await ola.send(.put, "social/settings",
                                                                                   SocialSettings(on: false, activity: true, requests: true, hidden: ["Kim"])))
            #expect(out == SocialOverview(me: "Ola", settings: SocialSettings(activity: true, requests: true, hidden: ["Kim"])))
            #expect(try await owner.social().people.isEmpty)
            #expect(try await listeners() == 0)
            let kept = try String(contentsOf: w.config.data.appending(path: "social.json"), encoding: .utf8)
            #expect(!kept.contains("Two"))
            #expect(!kept.contains("j1") && !kept.contains("j2"))
            #expect(kept.contains("Kim"))
            try await everything()
            #expect(try await owner.social().people == [SocialPerson(name: "Ola", recent: [])])
            #expect(try await owner.social().picks.isEmpty)
            #expect(try await owner.get(Job.self, "jobs/j1").votes == nil)
        }
    }

    // MARK: Plays

    @Test func aPrivateSessionStaysPrivate() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _ async throws in
            try await owner.share()
            let before = w.clock.now
            w.clock.advance(600)
            try await ola.share(activity: true)
            // Heard offline before any of this was on, told now.
            try await ola.played("Before", at: before)
            #expect(try await owner.recent(of: "Ola") == [])
            w.clock.advance(10)
            try await ola.played("Shared", at: w.clock.now)
            try await ola.listen(SocialListen.playing, "Shared", at: w.clock.now)
            #expect(try await owner.social().people.first?.playing?.title == "Shared")

            w.clock.advance(100)
            try await ola.share(activity: true, paused: true)
            #expect(try await owner.social().people.first?.playing == nil)
            #expect(try await owner.recent(of: "Ola") == ["Shared"]) // what was there stays
            w.clock.advance(100)
            let during = w.clock.now
            try await ola.played("Private", at: during)
            try await ola.listen(SocialListen.playing, "Private", at: during)
            #expect(try await owner.social().people.first?.playing == nil)

            w.clock.advance(100)
            try await ola.share(activity: true)
            try await ola.played("Private", at: during)
            #expect(try await owner.recent(of: "Ola") == ["Shared"])
            w.clock.advance(1)
            try await ola.played("After", at: w.clock.now)
            #expect(try await owner.recent(of: "Ola") == ["After", "Shared"])
            // Saving the settings again starts nothing over.
            try await ola.share(activity: true, music: true)
            #expect(try await owner.recent(of: "Ola") == ["After", "Shared"])
        }
    }

    /// A phone says every minute that it's still playing: a pause shows at once, and one that's closed or out of reach
    /// is forgotten soon after.
    @Test func playingNowIsAsLongAsThePhoneSaysSo() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _ async throws in
            try await owner.share()
            try await ola.share(activity: true)
            func playing() async throws -> SocialPlay? { try await owner.social().people.first?.playing }
            let start = w.clock.now
            for _ in 1 ... 10 {
                try await ola.listen(SocialListen.playing, "Long One", at: start)
                w.clock.advance(60)
            }
            // Still the one it was, since when it was first told.
            #expect(try await playing() == SocialPlay(title: "Long One", artist: "Band", at: start))
            w.clock.advance(89)
            #expect(try await playing() != nil)
            w.clock.advance(2)
            #expect(try await playing() == nil)

            try await ola.listen(SocialListen.playing, "Next", at: w.clock.now)
            #expect(try await playing()?.title == "Next")
            try await ola.listen(SocialListen.stopped, "Next", at: w.clock.now)
            #expect(try await playing() == nil)
            // Playing isn't played, and what it was isn't kept over a restart.
            #expect(try await owner.recent(of: "Ola") == [])
        }
    }

    @Test func theLastTenInOrderEachOnce() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _ async throws in
            try await owner.share()
            try await ola.share(activity: true)
            let start = w.clock.now
            w.clock.advance(20000)
            for n in [5, 1, 12, 3, 9, 7, 2, 11, 4, 10, 6, 8] { try await ola.played("Song \(n)", at: start + Double(n) * 300) }
            try await ola.played("Song 12", at: start + 12 * 300) // told twice
            #expect(try await owner.recent(of: "Ola") == (3 ... 12).reversed().map { "Song \($0)" })
            // The same song again later is another play.
            try await ola.played("Song 12", at: start + 13 * 300)
            #expect(try await owner.recent(of: "Ola")?.prefix(2) == ["Song 12", "Song 12"])
        }
    }

    @Test func nonsenseIsDropped() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _ async throws in
            try await owner.share()
            try await ola.share(activity: true)
            let on = w.clock.now
            w.clock.advance(20 * 86400)
            let t = w.clock.now
            try await ola.played("From the future", at: t + 301)
            try await ola.played("Two weeks late", at: t - 14 * 86400 - 1)
            try await ola.played("Never", at: -1e300)
            try await ola.played("Always", at: 1e300)
            try await ola.played(" \n\t ", at: t)
            try await ola.listen("humming", "From a newer phone", at: t)
            try await ola.listen(SocialListen.playing, "", at: t)
            #expect(try await owner.social().people == [SocialPerson(name: "Ola", recent: [])])
            #expect(on < t)
            // Not a listen at all.
            #expect(try await ola.status(.post, "social/listens", ["title": "x"]) == .badRequest)

            try await ola.played("A\nlong   " + String(repeating: "x", count: 5000), artist: " ", at: t + 299)
            // One letter under a mountain of accents is one character.
            try await ola.played("e" + String(repeating: "\u{301}", count: 50000), at: t)
            let plays = try #require(try await owner.social().people.first?.recent)
            #expect(plays.count == 2)
            #expect(plays[0].title.hasPrefix("A long xxx") && plays[0].title.count == 200)
            #expect(plays[0].artist == nil)
            #expect(plays[1].title.utf8.count < 5000)
        }
    }

    /// Each person is given the ids of their own catalogue, or none.
    @Test func aFriendsPlayIsFoundInYourOwnCatalogue() async throws {
        let w = try await Self.world { w in
            try Self.album(w.ola.appending(path: "Band - Hers"), ["Only Hers", "Both"])
            try Self.album(w.kim.appending(path: "Band - Kims"), ["Both"])
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            for phone in [owner, kim] { try await phone.share() }
            try await ola.share(activity: true)
            let hers = try #require(try await ola.album("Hers"))
            for (n, track) in try await ola.tracks(hers.id).enumerated() {
                try await ola.played(track.title, at: w.clock.now + Double(n), track: track.id)
            }
            // The owner has neither. Kim has a copy of one of them: hers is the one she gets.
            #expect(try await owner.social().people.first { $0.name == "Ola" }?.recent?.allSatisfy { $0.trackID == nil && $0.albumID == nil } == true)
            let kims = try #require(try await kim.album("Kims"))
            let seen = try #require(try await kim.social().people.first { $0.name == "Ola" }?.recent)
            #expect(seen.map(\.title) == ["Both", "Only Hers"])
            let copy = try #require(try await kim.tracks(kims.id).first)
            #expect(seen[0].trackID == copy.id && seen[0].albumID == kims.id)
            #expect(seen[1].trackID == nil)
            // Once Ola shares her music, the very song she played.
            try await ola.share(activity: true, music: true)
            #expect(try await owner.social().people.first { $0.name == "Ola" }?.recent?.allSatisfy { $0.albumID == hers.id } == true)
        }
    }

    // MARK: Brought here by

    @Test func whoBroughtAnAlbum() async throws {
        let w = try await Self.world { w in
            try Self.album(w.config.library.appending(path: "Band - Mine"), ["One"], daysAgo: 40)
            try Self.album(w.ola.appending(path: "Band - Hers"), ["Two"], daysAgo: 20)
            try Self.album(w.mounted.appending(path: "Band - There Already"), ["Three"])
            try Self.song(w.ola.appending(path: "Songs/Loose.flac"), "Loose", album: "Somewhere")
            // Comes two days after the clock starts.
            try Self.album(w.ola.appending(path: "Band - Later"), ["Four"], daysAgo: -3)
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            for phone in [owner, ola, kim] { try await phone.share(activity: true, music: true) }
            // Filed before anyone wrote it down: whose folder it's in, and its newest file.
            let mine = try #require(try await ola.album("Mine")?.brought), hers = try #require(try await owner.album("Hers")?.brought)
            #expect(mine.user == "owner" && !mine.you && mine.listeners == nil)
            #expect(abs(mine.at - (Date().timeIntervalSince1970 - 40 * 86400)) < 60)
            #expect(hers.user == "Ola" && !hers.you)
            #expect(abs(hers.at - (Date().timeIntervalSince1970 - 20 * 86400)) < 60)
            #expect(try await ola.album("Hers")?.brought?.you == true)
            #expect(try await owner.album("Mine")?.brought?.you == true)
            for phone in [owner, ola, kim] {
                #expect(try await phone.album("There Already")?.brought == nil)
                let songs = try #require(try await phone.album("Songs"))
                #expect(songs.loose == true && songs.brought == nil)
            }
            // Not a playlist either.
            _ = await w.importer.add(ImportRequest(playlist: "Mix", quality: .efficient, tracks: [
                ImportTrack(title: "One", artist: "Band", album: nil, seconds: nil, isrc: nil),
            ]), user: "owner")
            let mix = try #require(try await owner.get([CatalogAlbum].self, "catalog/playlists").first)
            #expect(mix.brought == nil)

            // How many it reached: told to the one who brought it, on its own page, counting each person once.
            let album = try #require(try await ola.album("Hers"))
            let track = try #require(try await ola.tracks(album.id).first)
            func reached(_ phone: Phone) async throws -> Int? { try await phone.get(CatalogAlbumDetail.self, "catalog/albums/\(album.id)").album.brought?.listeners }
            #expect(try await reached(ola) == 0)
            for n in 0 ..< 3 { try await owner.played("Two", at: w.clock.now + Double(n), track: track.id) }
            try await ola.played("Two", at: w.clock.now, track: track.id) // her own don't count
            #expect(try await reached(ola) == 1)
            try await kim.played("Two", at: w.clock.now) // from her iPhone: the same song by name
            #expect(try await reached(ola) == 2)
            #expect(try await reached(owner) == nil)
            #expect(try await ola.album("Hers")?.brought?.listeners == nil)
            try await kim.share(activity: true, music: true, hidden: ["Ola"])
            #expect(try await reached(ola) == 1)

            // Only what's played since it came counts: not an album of the same name that was there before.
            let later = try #require(try await ola.album("Later")).id
            func since() async throws -> Int? { try await ola.get(CatalogAlbumDetail.self, "catalog/albums/\(later)").album.brought?.listeners }
            try await owner.played("Four", at: w.clock.now)
            #expect(try await since() == 0)
            w.clock.advance(3 * 86400)
            try await owner.played("Four", at: w.clock.now)
            #expect(try await since() == 1)

            // Whoever stops sharing it takes their name off, for themselves too.
            try await owner.share()
            #expect(try await ola.album("Mine")?.brought == nil)
            #expect(try await owner.album("Mine")?.brought == nil)
        }
    }

    /// Both ways the pipeline files an album write down who and when, and a file with an old date doesn't change it.
    @Test func thePipelineWritesDownWhoBroughtIt() async throws {
        let item = InboxItem(id: "jaaaaaaaaaa", kind: .album, title: "Delivered", artist: "Band", verdict: .lossless, format: nil, files: [])
        var streamed = try Self.job("jbbbbbbbbbb", "owner", "Streamed", .finishing, stream: true)
        streamed.keep = true
        let w = try await Self.world(jobs: [Self.job("jaaaaaaaaaa", "Ola", "Delivered", .ready, item: item), streamed]) { w in
            for (id, title) in [("jaaaaaaaaaa", "Delivered"), ("jbbbbbbbbbb", "Streamed")] {
                let inbox = w.config.inbox.appending(path: id)
                try Self.song(inbox.appending(path: "01 - Song.flac"), "Song", album: title, daysAgo: 400)
                try Data([0xFF, 0xD8]).write(to: inbox.appending(path: "cover.jpg"))
            }
        }
        try await Self.phones(w) { owner, ola, _ async throws in
            for phone in [owner, ola] { try await phone.share(music: true) }
            #expect(try await ola.status(.post, "inbox/jaaaaaaaaaa/delivered") == .noContent)
            await w.pipeline.start()
            let deadline = Date.now.addingTimeInterval(20)
            while await w.pipeline.provenance.entries.count < 2, Date.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
            await w.catalog.invalidate()
            let delivered = try #require(try await owner.album("Delivered")?.brought), kept = try #require(try await ola.album("Streamed")?.brought)
            #expect(delivered.user == "Ola" && abs(delivered.at - Date().timeIntervalSince1970) < 60)
            #expect(kept.user == "owner" && abs(kept.at - Date().timeIntervalSince1970) < 60)
            // The same after a restart, until the folder's gone for good.
            let again = Provenance(file: w.config.data.appending(path: "brought.json"))
            #expect(await again.entries.count == 2)
            try FileManager.default.removeItem(at: w.ola.appending(path: "Band - Delivered"))
            await again.tidy()
            await again.tidy(now: Date().timeIntervalSince1970 + 9 * 86400)
            #expect(await again.entries.values.map(\.user) == ["owner"])
        }
    }

    // MARK: Shared music

    @Test func sharedMusicComesAndGoes() async throws {
        let w = try await Self.world { w in
            try Self.album(w.ola.appending(path: "Band - Hers"), ["One"])
            try Self.album(w.config.music.appending(path: "stream/Ola/j1"), ["Passing", "Through"])
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            _ = await w.importer.add(ImportRequest(playlist: "Mix", quality: .efficient, tracks: [
                ImportTrack(title: "One", artist: "Band", album: nil, seconds: nil, isrc: nil),
            ]), user: "owner")
            let album = try #require(try await ola.album("Hers"))
            let track = try #require(try await ola.tracks(album.id).first)
            let streamed = try #require(try await ola.albums().first { $0.id != album.id })
            let passing = try #require(try await ola.tracks(streamed.id).first)

            /// Everywhere it could turn up, the ids remembered from before included.
            func there(_ phone: Phone) async throws -> [Bool] {
                [try await phone.album("Hers") != nil,
                 try await phone.status(.get, "catalog/albums/\(album.id)") == .ok,
                 try await phone.status(.get, "catalog/tracks/\(track.id)") == .ok,
                 try await phone.status(.get, "catalog/albums/\(album.id)/cover") == .ok,
                 try await phone.status(.get, "catalog/tracks/\(track.id)/cover") == .ok]
            }
            let all = [Bool](repeating: true, count: 5), none = [Bool](repeating: false, count: 5)
            func mix() async throws -> Int { try await owner.get([CatalogAlbum].self, "catalog/playlists").count }

            #expect(try await there(ola) == all)
            for phone in [owner, kim] { #expect(try await there(phone) == none) }
            // She shares, they aren't in: still nothing.
            try await ola.share(music: true)
            #expect(try await there(owner) == none)
            try await owner.share()
            #expect(try await there(owner) == all)
            #expect(try await there(kim) == none)
            #expect(try await mix() == 1)
            // What she played from search and didn't keep is never anyone else's.
            #expect(try await owner.albums().map(\.title) == ["Hers"])
            for path in ["catalog/albums/\(streamed.id)", "catalog/tracks/\(passing.id)", "catalog/albums/\(streamed.id)/cover", "catalog/tracks/\(passing.id)/cover"] {
                #expect(try await ola.status(.get, path) == .ok, "\(path)")
                #expect(try await owner.status(.get, path) == .notFound, "\(path)")
            }

            // Gone at once: she stops sharing it, she hides them, they hide her, they leave, she leaves.
            try await ola.share()
            #expect(try await there(owner) == none)
            #expect(try await mix() == 0)
            try await ola.share(music: true, hidden: ["owner"])
            #expect(try await there(owner) == none)
            try await ola.share(music: true)
            #expect(try await there(owner) == all)
            try await owner.share(hidden: ["Ola"])
            #expect(try await there(owner) == none)
            #expect(try await owner.status(.put, "social/settings", SocialSettings()) == .ok)
            #expect(try await there(owner) == none)
            try await owner.share()
            #expect(try await there(owner) == all)
            #expect(try await ola.status(.put, "social/settings", SocialSettings(on: false, music: true)) == .ok)
            #expect(try await there(owner) == none)
            #expect(try await there(ola) == all)
        }
    }

    @Test func nobodyDeletesWhatAFriendShares() async throws {
        let w = try await Self.world { w in
            try Self.album(w.ola.appending(path: "Band - Hers"), ["One", "Two"])
            try Self.album(w.kim.appending(path: "Band - Kims"), ["Three"])
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            for phone in [owner, ola, kim] { try await phone.share(music: true) }
            let album = try #require(try await ola.album("Hers"))
            let tracks = try await ola.tracks(album.id).map(\.id)
            let kims = try #require(try await kim.tracks(try await kim.album("Kims")!.id).first).id
            // The owner's phone, the server's command line and another friend alike.
            for other in [owner, Phone(client: owner.client, token: w.auth.adminToken), kim] {
                #expect(try await other.album("Hers")?.removable == false)
                for dry in [true, false] {
                    for body in [CatalogRemoveRequest(album: album.id, keepPlaylistSongs: true, dryRun: dry),
                                 CatalogRemoveRequest(tracks: tracks, keepPlaylistSongs: false, dryRun: dry),
                                 CatalogRemoveRequest(tracks: [tracks[0]], keepPlaylistSongs: false, dryRun: dry),
                                 // One of Kim's own among them doesn't let the other through.
                                 CatalogRemoveRequest(tracks: [kims, tracks[0]], keepPlaylistSongs: false, dryRun: dry)] {
                        #expect(try await other.status(.post, "catalog/remove", body) == .forbidden)
                    }
                }
            }
            #expect(Self.exists(w.ola.appending(path: "Band - Hers/01 - One.flac")) && Self.exists(w.ola.appending(path: "Band - Hers/02 - Two.flac")))
            #expect(Self.exists(w.kim.appending(path: "Band - Kims/01 - Three.flac")))
            // Not shared any more: there's nothing there to refuse.
            try await ola.share()
            #expect(try await owner.status(.post, "catalog/remove", CatalogRemoveRequest(album: album.id, keepPlaylistSongs: true, dryRun: false)) == .notFound)
            // Hers to delete, as before, and to put back.
            try await ola.share(music: true)
            #expect(try await ola.album("Hers")?.removable == true)
            let gone = try JoinTests.decode(CatalogRemoval.self, try await ola.send(.post, "catalog/remove", CatalogRemoveRequest(album: album.id, keepPlaylistSongs: true, dryRun: false)))
            #expect(gone.songs == 2)
            #expect(try await owner.album("Hers") == nil)
            #expect(try await owner.status(.post, "catalog/restore/\(gone.undo!)") == .notFound)
            #expect(try await ola.status(.post, "catalog/restore/\(gone.undo!)") == .noContent)
            #expect(try await owner.album("Hers") != nil)
        }
    }

    @Test func aPlaylistKeepsAFriendsSong() async throws {
        let w = try await Self.world { w in
            try Self.album(w.ola.appending(path: "Band - Hers"), ["Needed", "Not"], daysAgo: 90)
        }
        try await Self.phones(w) { owner, ola, _ async throws in
            _ = await w.importer.add(ImportRequest(playlist: "Owner's Secret Mix", quality: .efficient, tracks: [
                ImportTrack(title: "Needed", artist: "Band", album: nil, seconds: nil, isrc: nil),
            ]), user: "owner")
            let album = try #require(try await ola.album("Hers"))
            func plan() async throws -> CatalogRemoval {
                try JoinTests.decode(CatalogRemoval.self, try await ola.send(.post, "catalog/remove", CatalogRemoveRequest(album: album.id, keepPlaylistSongs: true, dryRun: true)))
            }
            #expect(try await plan().kept == 0)
            try await owner.share()
            try await ola.share(music: true)
            // It stays for the owner's playlist, whose name isn't hers to know.
            let shared = try await plan()
            #expect(shared.songs == 1 && shared.kept == 1)
            #expect(shared.playlists == [CatalogRemoval.friends])

            // The server's own tidying leaves it be too.
            let retention = Retention(config: w.config, auth: w.auth, catalog: w.catalog, importer: w.importer, trash: w.trash, social: w.social)
            let not = try #require(try await ola.tracks(album.id).first { $0.title == "Not" })
            #expect(await retention.setting(asking: 30).bytes == not.bytes)

            #expect(try await ola.status(.post, "catalog/remove", CatalogRemoveRequest(album: album.id, keepPlaylistSongs: true, dryRun: false)) == .ok)
            #expect(Self.exists(w.ola.appending(path: "Songs/01 - Needed.flac")))
            #expect(!Self.exists(w.ola.appending(path: "Band - Hers")))
            #expect(try await owner.get([CatalogAlbum].self, "catalog/playlists").first?.songs == 1)
        }
    }

    /// A request's body that something happens before.
    struct Slow: AsyncSequence, Sendable {
        let body: ByteBuffer
        let before: @Sendable () async -> Void

        struct Iterator: AsyncIteratorProtocol {
            var left: Slow?
            mutating func next() async -> ByteBuffer? {
                guard let now = left else { return nil }
                left = nil
                await now.before()
                return now.body
            }
        }

        func makeAsyncIterator() -> Iterator { Iterator(left: self) }
    }

    /// What a friend shares can be gone tomorrow: it's no reason to throw away the copy a playlist's owner has.
    @Test func aFriendsCopyIsNoReplacement() async throws {
        let w = try await Self.world { w in
            try Self.album(w.config.library.appending(path: "Band - Mine"), ["Needed", "Not"], daysAgo: 90)
            try Self.album(w.ola.appending(path: "Band - Hers"), ["Needed"])
        }
        try await Self.phones(w) { owner, ola, _ async throws in
            _ = await w.importer.add(ImportRequest(playlist: "Mix", quality: .efficient, tracks: [
                ImportTrack(title: "Needed", artist: "Band", album: nil, seconds: nil, isrc: nil),
            ]), user: "owner")
            try await owner.share()
            try await ola.share(music: true)
            let album = try #require(try await owner.album("Mine"))
            let not = try #require(try await owner.tracks(album.id).first { $0.title == "Not" })
            let retention = Retention(config: w.config, auth: w.auth, catalog: w.catalog, importer: w.importer, trash: w.trash, social: w.social)
            #expect(await retention.setting(asking: 30).bytes == not.bytes)

            let gone = try JoinTests.decode(CatalogRemoval.self, try await owner.send(.post, "catalog/remove", CatalogRemoveRequest(
                album: album.id, keepPlaylistSongs: true, dryRun: false)))
            #expect(gone.songs == 1 && gone.kept == 1 && gone.playlists == ["Mix"])
            try await ola.share(music: false)
            #expect(try await owner.get([CatalogAlbum].self, "catalog/playlists").first?.songs == 1)
        }
    }

    /// "A:B" and "A-B" file into one folder: it isn't shared until both say so.
    @Test func aFolderOfTwoIsSharedOnceBothDo() async throws {
        let w = try await Self.world { w in try Self.album(w.config.music.appending(path: "users/A-B/Band - Whose"), ["One"]) }
        for name in ["A:B", "A-B"] { _ = try await w.auth.newCode(urls: [], user: name, priority: nil, days: 7) }
        try await Self.phones(w) { owner, _, _ async throws in
            try await owner.share()
            await w.social.set(SocialSettings(on: true, music: true), for: "A-B")
            #expect(try await owner.album("Whose") == nil)
            await w.social.set(SocialSettings(on: true, music: true), for: "A:B")
            #expect(try await owner.album("Whose") != nil)
        }
    }

    /// Let through with a phone's token, and taken off the server while the rest of the request is still on its way: nobody
    /// by then, and above all not the owner.
    @Test func takenOffMidRequestIsNobody() async throws {
        let w = try await Self.world { w in try Self.album(w.config.library.appending(path: "Band - Mine"), ["One"]) }
        defer { try? FileManager.default.removeItem(at: w.root) }
        let album = try #require(await w.catalog.list().first), searches = Searches(sources: []), auth = w.auth
        let responder = MemusicServer.routes(
            config: w.config, auth: auth, sources: [], searches: searches, pipeline: w.pipeline, importer: w.importer,
            upgrader: Upgrader(config: w.config, auth: auth, searches: searches, pipeline: w.pipeline), catalog: w.catalog,
            backups: Backups(config: w.config), trash: w.trash,
            joins: Joins(config: w.config, auth: auth, notifier: nil), social: w.social).buildResponder()
        let body = ByteBuffer(data: try JSONEncoder().encode(CatalogRemoveRequest(album: album.id, keepPlaylistSongs: false, dryRun: false)))
        // Only once somebody reads it, which is after the token was checked.
        let slow = Slow(body: body) { _ = try? await auth.removeUser("Ola") }
        var head = HTTPRequest(method: .post, scheme: "http", authority: "localhost", path: "/v1/catalog/remove")
        head.headerFields = JoinTests.bearer(try #require(w.tokens["Ola"]))
        let context = MemusicRequestContext(source: ApplicationRequestContextSource(channel: NIOAsyncTestingChannel(), logger: Logger(label: "test")))
        let answer = try await responder.respond(to: Request(head: head, body: RequestBody(asyncSequence: slow)), context: context)
        #expect(answer.status == .unauthorized)
        #expect(await w.catalog.list().count == 1 && Self.exists(w.config.library.appending(path: "Band - Mine")))
    }

    // MARK: Picks

    /// A picture goes where a name does: a JPEG and nothing else, for whoever sees them, and gone when they are.
    @Test func pictures() async throws {
        let w = try await Self.world(), folder = w.config.data.appending(path: "pictures")
        try await Self.phones(w) { owner, ola, kim async throws in
            let one: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3], two: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 4, 5, 6]
            @Sendable func put(_ phone: Phone, _ bytes: [UInt8]) async throws -> TestResponse {
                try await phone.client.execute(uri: "/v1/social/picture", method: .put, headers: JoinTests.bearer(phone.token), body: ByteBuffer(bytes: bytes))
            }
            func kept() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0 }
            #expect(try await put(ola, one).status == .forbidden)
            for phone in [owner, ola] { try await phone.share() }
            #expect(try await put(ola, Array("<html>hello there</html>".utf8)).status == .badRequest)
            #expect(try await put(ola, one + [UInt8](repeating: 0, count: SocialPerson.pictureBytes)).status == .contentTooLarge)
            #expect(try await owner.social().people.first?.picture == nil && kept() == 0)

            let first = try #require(try JoinTests.decode(SocialOverview.self, try await put(ola, one)).picture)
            #expect(try await owner.social().people.first?.picture == first)
            let seen = try await owner.send(.get, "social/people/Ola/picture")
            #expect(Array(buffer: seen.body) == one && seen.headers[.contentType] == "image/jpeg")
            #expect(try await ola.status(.get, "social/people/Ola/picture") == .ok)
            // Not in, hidden, without one, or nobody: all the same.
            #expect(try await kim.status(.get, "social/people/Ola/picture") == .notFound)
            #expect(try await owner.status(.get, "social/people/Nobody/picture") == .notFound)
            #expect(try await ola.status(.get, "social/people/owner/picture") == .notFound)
            try await ola.share(hidden: ["owner"])
            #expect(try await owner.status(.get, "social/people/Ola/picture") == .notFound)
            try await ola.share()

            // A new one is another word, and the old one isn't kept.
            let second = try JoinTests.decode(SocialOverview.self, try await put(ola, two)).picture
            #expect(second != nil && second != first && kept() == 1)
            #expect(Array(buffer: try await owner.send(.get, "social/people/Ola/picture").body) == two)
            #expect(try JoinTests.decode(SocialOverview.self, try await ola.send(.delete, "social/picture")).picture == nil && kept() == 0)

            // Out of Friends, or off the server: it goes too.
            _ = try await put(ola, one)
            #expect(try await ola.status(.put, "social/settings", SocialSettings()) == .ok)
            #expect(kept() == 0)
            #expect(try await ola.share().picture == nil)
            _ = try await put(ola, one)
            await w.social.forget("Ola")
            #expect(kept() == 0)
        }
    }

    @Test func picks() async throws {
        let w = try await Self.world { w in
            try Self.album(w.ola.appending(path: "Band - Hers (1994)"), ["One"])
            try Self.album(w.config.library.appending(path: "Band - Shared"), ["Two"])
            try Self.song(w.ola.appending(path: "Songs/Loose.flac"), "Loose", album: "Somewhere")
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            let hers = try #require(try await ola.albums().first { $0.year == "1994" })
            let songs = try #require(try await ola.album("Songs")), shared = try #require(try await ola.album("Shared"))
            _ = await w.importer.add(ImportRequest(playlist: "Mix", quality: .efficient, tracks: [
                ImportTrack(title: "One", artist: "Band", album: nil, seconds: nil, isrc: nil),
            ]), user: "Ola")
            let mix = try #require(try await ola.get([CatalogAlbum].self, "catalog/playlists").first)

            #expect(try await ola.status(.put, "social/pick", PickRequest(album: songs.id)) == .badRequest)
            #expect(try await ola.status(.put, "social/pick", PickRequest(album: mix.id)) == .badRequest)
            #expect(try await ola.status(.put, "social/pick", PickRequest(album: "nope")) == .notFound)
            // Hers, which the owner can't see: the same as one that isn't there.
            #expect(try await owner.status(.put, "social/pick", PickRequest(album: hers.id)) == .notFound)
            #expect(try await owner.social().picks.isEmpty)

            let note = "Side two,\n  start to finish. " + String(repeating: "👨‍👩‍👧", count: 200)
            #expect(try await ola.status(.put, "social/pick", PickRequest(album: hers.id, note: note)) == .noContent)
            let pick = try #require(try await owner.social().picks.first)
            #expect(pick.user == "Ola" && pick.title == hers.title && pick.artist == "Band" && pick.year == "1994" && pick.at == w.clock.now)
            #expect(pick.note?.hasPrefix("Side two, start to finish. 👨‍👩‍👧") == true)
            #expect(pick.note?.count == PickRequest.noteLimit)
            // Told of it either way; played only by those who can.
            #expect(pick.albumID == nil)
            #expect(try await ola.social().picks.first?.albumID == hers.id)
            try await ola.share(music: true)
            #expect(try await owner.social().picks.first?.albumID == hers.id)

            // Newest first, and the next one takes its place.
            w.clock.advance(10)
            #expect(try await owner.status(.put, "social/pick", PickRequest(album: shared.id, note: "  ")) == .noContent)
            #expect(try await kim.social().picks.map(\.user) == ["owner", "Ola"])
            #expect(try await kim.social().picks.first?.note == nil)
            w.clock.advance(10)
            #expect(try await ola.status(.put, "social/pick", PickRequest(album: shared.id)) == .noContent)
            #expect(try await kim.social().picks.map(\.title) == ["Shared", "Shared"])
            #expect(try await ola.status(.delete, "social/pick") == .noContent)
            #expect(try await kim.social().picks.map(\.user) == ["owner"])
        }
    }

    // MARK: +1s

    @Test func requestsAndWhoWantsThemToo() async throws {
        let w = try await Self.world(jobs: [
            Self.job("coming", "Ola", "On Its Way", .downloading, created: 10), Self.job("ready", "Ola", "Nearly", .ready, created: 20),
            Self.job("missing", "Ola", "Nowhere", .failed, created: 30), Self.job("fake", "Ola", "Fakes", .rejected, created: 40),
            Self.job("here", "Ola", "Got It", .delivered, created: 50), Self.job("import", "Ola", "Of A Playlist", importID: "i1", created: 60),
            Self.job("upgrade", "Ola", "An MP3 Of Hers", replaces: "a1", created: 65), Self.job("played", "Ola", "Played Now", stream: true, created: 70), Self.job("mine", "owner", "Mine", created: 5),
        ])
        try await Self.phones(w) { owner, ola, kim async throws in
            for phone in [owner, kim] { try await phone.share(requests: true) }
            #expect(try await owner.status(.put, "social/requests/missing/vote") == .notFound) // she isn't in
            try await ola.share(requests: true)

            // Newest first until somebody wants one.
            let list = try await owner.social().requests
            #expect(list.map(\.id) == ["fake", "missing", "ready", "coming", "mine"])
            #expect(list.map(\.state) == ["missing", "missing", "coming", "coming", "coming"])
            #expect(list[1] == SharedRequest(id: "missing", user: "Ola", title: "Nowhere", artist: "Band", kind: .album, state: "missing", created: 30))
            // Not a word on where from, which copy, how far along or what went wrong.
            let raw = String(buffer: try await owner.send(.get, "social").body)
            #expect(raw.contains("Nowhere") && !raw.contains("secret") && !raw.contains("FLAC") && !raw.contains("progress"))

            for id in ["here", "import", "upgrade", "played", "nope"] {
                #expect(try await owner.status(.put, "social/requests/\(id)/vote") == .notFound, "\(id)")
                #expect(try await owner.status(.delete, "social/requests/\(id)/vote") == .notFound, "\(id)")
            }
            #expect(try await ola.status(.put, "social/requests/missing/vote") == .badRequest)

            // Twice is once.
            for _ in 1 ... 2 { #expect(try await owner.status(.put, "social/requests/missing/vote") == .noContent) }
            #expect(try await kim.status(.put, "social/requests/missing/vote") == .noContent)
            #expect(try await kim.status(.put, "social/requests/coming/vote") == .noContent)
            let wanted = try await owner.social().requests
            #expect(wanted.map(\.id).prefix(2) == ["missing", "coming"])
            #expect(wanted[0].votes == 2 && wanted[0].voters == ["Kim", "owner"] && wanted[0].voted)
            #expect(wanted[1].votes == 1 && wanted[1].voters == ["Kim"] && !wanted[1].voted)

            // How many, for the one who asked and for the owner; nil when it's none; never in jobs.json.
            #expect(try await ola.get(Job.self, "jobs/missing").votes == 2)
            #expect(try await ola.get([Job].self, "jobs").filter { $0.votes != nil }.map(\.id) == ["missing", "coming"])
            #expect(try await owner.get([Job].self, "owner/jobs").first { $0.id == "coming" }?.votes == 1)
            #expect(try await owner.get([Job].self, "jobs").allSatisfy { $0.votes == nil })
            #expect(try !String(contentsOf: w.config.data.appending(path: "jobs.json"), encoding: .utf8).contains("votes"))

            // The owner doesn't see Kim: it's still two who want it, and only one with a name.
            try await owner.share(requests: true, hidden: ["Kim"])
            let hiding = try #require(try await owner.social().requests.first { $0.id == "missing" })
            #expect(hiding.votes == 2 && hiding.voters == ["owner"])

            // Taken back.
            #expect(try await owner.status(.delete, "social/requests/missing/vote") == .noContent)
            #expect(try await owner.status(.delete, "social/requests/missing/vote") == .noContent)
            #expect(try await ola.get(Job.self, "jobs/missing").votes == 1)
            #expect(try await ola.social().requests.first { $0.id == "missing" }?.voters == ["Kim"])
        }
    }

    /// "Get this for me too": one that's ready lands with everyone who wanted it, once on the disk, and theirs is thrown away
    /// when their phone has it.
    @Test func aPlusOneBringsItToYouToo() async throws {
        func item(_ id: String) -> InboxItem {
            InboxItem(id: id, kind: .album, title: "Nearly", artist: "Band", verdict: .lossless, format: "FLAC",
                      files: [InboxItem.File(id: "\(id)-0", path: "Nearly/01.flac", bytes: 5)])
        }
        let w = try await Self.world(jobs: [
            Self.job("jready00000", "Ola", "Nearly", .ready, item: item("jready00000")), Self.job("jlost000000", "Ola", "Nowhere", .failed),
        ]) { w in
            let folder = w.config.inbox.appending(path: "jready00000")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("music".utf8).write(to: folder.appending(path: "01.flac"))
        }
        await w.pipeline.whenReady { await w.social.getting($0) }
        try await Self.phones(w) { owner, ola, kim async throws in
            for phone in [owner, ola, kim] { try await phone.share(requests: true) }
            #expect(try await owner.get([InboxItem].self, "inbox").isEmpty)
            #expect(try await owner.status(.put, "social/requests/jready00000/vote") == .noContent)
            #expect(try await kim.status(.put, "social/requests/jready00000/vote") == .noContent)

            // Theirs, under names of their own, and nothing of whose it was or where from.
            let got = try #require(try await owner.get([InboxItem].self, "inbox").first)
            #expect(got.title == "Nearly" && got.id != "jready00000" && got.files.count == 1)
            #expect(try await String(buffer: owner.send(.get, "files/\(got.files[0].id)").body) == "music")
            let job = try #require(try await owner.get([Job].self, "jobs").first)
            #expect(job.id == got.id && job.from == "Ola" && job.state == .ready && job.playlist == nil)
            #expect(try await !String(buffer: owner.send(.get, "jobs").body).contains("secret"))
            // One file, three names for it.
            let file = w.config.inbox.appending(path: "\(got.id)/01.flac").path
            #expect(try FileManager.default.attributesOfItem(atPath: file)[.referenceCount] as? Int == 3)
            // It isn't a request of theirs for the others to want.
            #expect(try await kim.social().requests.map(\.id).sorted() == ["jlost000000", "jready00000"])

            // Taken back: gone again. Given twice: once.
            #expect(try await kim.status(.delete, "social/requests/jready00000/vote") == .noContent)
            #expect(try await kim.get([InboxItem].self, "inbox").isEmpty)
            for _ in 1 ... 2 { #expect(try await kim.status(.put, "social/requests/jready00000/vote") == .noContent) }
            #expect(try await kim.get([InboxItem].self, "inbox").count == 1)

            // Fetched: hers is kept in her folder, theirs nowhere.
            #expect(try await owner.status(.post, "inbox/\(got.id)/delivered") == .noContent)
            let left = try await owner.get([InboxItem].self, "inbox"), kept = try await owner.albums()
            #expect(left.isEmpty && kept.isEmpty)
            #expect(try await ola.status(.post, "inbox/jready00000/delivered") == .noContent)
            #expect(Self.exists(w.ola.appending(path: "Band - Nearly/01.flac")) && !Self.exists(URL(fileURLWithPath: file)))
            // Hers has been fetched, and Kim's is still there to fetch.
            #expect(try await kim.get([InboxItem].self, "inbox").count == 1)
        }
    }

    /// Between the +1 and the arrival people hide each other, leave, or are taken off; and what couldn't be found is asked
    /// for again.
    @Test func whoGetsItIsDecidedWhenItComes() async throws {
        let w = try await Self.world(jobs: [Self.job("jcoming0000", "Ola", "Coming", .downloading), Self.job("jlost000000", "Ola", "Nowhere", .failed)])
        try await Self.phones(w) { owner, ola, kim async throws in
            for phone in [owner, ola, kim] { try await phone.share(requests: true) }
            for phone in [owner, kim] {
                #expect(try await phone.status(.put, "social/requests/jcoming0000/vote") == .noContent)
                #expect(try await phone.status(.put, "social/requests/jlost000000/vote") == .noContent)
            }
            let coming = try #require(await w.pipeline.job("jcoming0000", for: nil))
            #expect(await w.social.getting(coming).map(\.user).sorted() == ["Kim", "owner"])
            try await ola.share(requests: true, hidden: ["Kim"])
            #expect(await w.social.getting(coming) == [Social.Taker(user: "owner")])
            try await ola.share(requests: true)
            _ = try await kim.send(.put, "social/settings", SocialSettings())
            #expect(await w.social.getting(coming) == [Social.Taker(user: "owner")])

            // The same album asked for again: whoever wanted it still does.
            let lost = try #require(await w.pipeline.job("jlost000000", for: nil))
            let again = await w.pipeline.add(try Offer(candidate: lost.candidate, payload: "again"), alternates: [], playlist: nil, user: "Ola")
            await w.social.carry(to: again, from: await w.pipeline.jobs(for: "Ola"))
            #expect(await w.social.getting(again) == [Social.Taker(user: "owner")])
            #expect(await w.social.getting(lost).isEmpty)
        }
    }

    // MARK: Who's gone, and what's kept

    @Test func removedAndInvitedAgainStartsFromOff() async throws {
        let w = try await Self.world(jobs: [Self.job("j1", "owner", "Wanted"), Self.job("j2", "Ola", "Hers")]) { w in
            try Self.album(w.ola.appending(path: "Band - Hers"), ["One"])
            try Self.album(w.config.library.appending(path: "Band - Shared"), ["Two"])
        }
        try await Self.phones(w) { owner, ola, kim async throws in
            try await owner.share(activity: true, music: true, requests: true)
            try await kim.share(hidden: ["Ola"])
            try await ola.share(activity: true, music: true, requests: true, hidden: ["Kim"])
            try await ola.played("Two", at: w.clock.now)
            try await ola.listen(SocialListen.playing, "Two", at: w.clock.now)
            let shared = try #require(try await owner.album("Shared"))
            #expect(try await ola.status(.put, "social/pick", PickRequest(album: shared.id)) == .noContent)
            #expect(try await ola.status(.put, "social/requests/j1/vote") == .noContent)
            #expect(try await owner.status(.put, "social/requests/j2/vote") == .noContent)

            #expect(try await owner.status(.delete, "owner/users/Ola") == .noContent)
            let without = try await owner.social()
            #expect(without.people.map(\.name) == ["Kim"] && without.picks.isEmpty)
            #expect(without.requests.map(\.id) == ["j1"] && without.requests.first?.votes == 0)
            #expect(try await owner.album("Hers") == nil)
            #expect(try await owner.get(CatalogAlbumDetail.self, "catalog/albums/\(shared.id)").album.brought?.listeners == 0)

            let code = try await w.auth.newCode(urls: [], user: "Ola", priority: nil, days: 7)
            let again = Phone(client: owner.client, token: try await w.auth.pair(code: code.code, device: "iPhone", from: nil))
            #expect(try await again.social() == SocialOverview(me: "Ola", settings: SocialSettings()))
            #expect(try await owner.social().people.map(\.name) == ["Kim"])
            try await again.share(activity: true, requests: true)
            #expect(try await owner.social().people.last == SocialPerson(name: "Ola", recent: []))
            #expect(try await again.get(Job.self, "jobs/j2").votes == nil)
            // Kim hid the name, and still does.
            #expect(try await kim.social().settings.hidden == ["Ola"])
            #expect(try await kim.social().people.map(\.name) == ["owner"])
        }
    }

    /// A phone from before `gifts` and `taste` turns something else off: those stay as they are.
    @Test func anOlderPhoneLeavesWhatItDoesntKnow() async throws {
        struct Old: Encodable { var on = true, activity = false, music = false, requests = false, paused = false, hidden: [String] = [] }
        let w = try await Self.world()
        try await Self.phones(w) { owner, _, _ async throws in
            #expect(try await owner.status(.put, "social/settings", SocialSettings(on: true, activity: true, gifts: true, taste: true)) == .ok)
            #expect(try await owner.status(.put, "social/settings", Old()) == .ok)
            let now = try await owner.social().settings
            #expect(now.gifts && now.taste && !now.activity)
            #expect(try await owner.status(.put, "social/settings", SocialSettings(on: true)) == .ok)
            #expect(try await owner.social().settings == SocialSettings(on: true))
        }
    }

    /// A damaged file isn't an empty one: it's kept, and without knowing who's on it the server doesn't start.
    @Test func aFileThatCantBeRead() async throws {
        let w = try await Self.world(), damaged = Data("{\"people\": {".utf8)
        defer { try? FileManager.default.removeItem(at: w.root) }
        try damaged.write(to: w.config.data.appending(path: "social.json"))
        _ = Social(config: w.config, auth: w.auth)
        let kept = try FileManager.default.contentsOfDirectory(at: w.config.data, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("social.json.unreadable-") }
        #expect(try kept.map { try Data(contentsOf: $0) } == [damaged])

        let users = w.config.data.appending(path: "users.json")
        try damaged.write(to: users)
        #expect(throws: (any Error).self) { try Auth(config: w.config) }
        #expect(try Data(contentsOf: users) == damaged)
    }

    @Test func keptOverARestart() async throws {
        let w = try await Self.world(jobs: [Self.job("j1", "owner", "Wanted")]) { w in
            try Self.album(w.config.library.appending(path: "Band - Shared"), ["Two"])
        }
        try await Self.phones(w) { owner, ola, _ async throws in
            try await owner.share(music: true, requests: true)
            let since = w.clock.now
            try await ola.share(activity: true, hidden: ["Kim"])
            try await ola.played("Two", at: w.clock.now)
            try await ola.listen(SocialListen.playing, "Two", at: w.clock.now)
            let shared = try #require(try await owner.album("Shared"))
            #expect(try await ola.status(.put, "social/pick", PickRequest(album: shared.id, note: "This")) == .noContent)
            #expect(try await ola.status(.put, "social/requests/j1/vote") == .noContent)

            let clock = w.clock
            let again = Social(config: w.config, auth: w.auth, now: { clock.now })
            var before = try await owner.social()
            let after = await again.overview(for: "owner", catalog: w.catalog, pipeline: w.pipeline)
            #expect(before.people.first?.playing != nil)
            before.people[0].playing = nil // only ever in memory
            #expect(after == before)
            #expect(after.requests.first?.voters == ["Ola"])
            #expect(await again.overview(for: "Ola", catalog: w.catalog, pipeline: w.pipeline).settings.hidden == ["Kim"])
            #expect(await again.listeners(of: shared.id, since: 0, for: "owner") == 1)
            // What was heard before she turned it on is still not told.
            await again.listen(SocialListen(state: "played", title: "Before", artist: nil, album: nil, seconds: nil, at: since - 5), from: "Ola", catalog: w.catalog)
            #expect(await again.overview(for: "owner", catalog: w.catalog, pipeline: w.pipeline).people.first?.recent?.map(\.title) == ["Two"])
        }
    }

    @Test func aCreditOutlastsTheTrash() async throws {
        let w = try await Self.world { w in try Self.album(w.ola.appending(path: "Band - Hers"), ["One"]) }
        defer { try? FileManager.default.removeItem(at: w.root) }
        let folder = w.ola.appending(path: "Band - Hers"), away = w.root.appending(path: "away"), fm = FileManager.default
        let noted = Provenance(file: w.config.data.appending(path: "brought.json"))
        await noted.filed(folder, by: "Ola")
        try fm.moveItem(at: folder, to: away)
        await noted.tidy(now: 1000)
        await noted.tidy(now: 1000 + 7 * 86400)
        #expect(await noted.entries.count == 1)
        // Back again, and gone again: counted from the start.
        try fm.moveItem(at: away, to: folder)
        await noted.tidy(now: 1000 + 8 * 86400)
        try fm.moveItem(at: folder, to: away)
        await noted.tidy(now: 1000 + 9 * 86400)
        await noted.tidy(now: 1000 + 16 * 86400)
        #expect(await noted.entries.count == 1)
        await noted.tidy(now: 1000 + 18 * 86400)
        #expect(await noted.entries.isEmpty)
    }

    @Test func whatsGoneIsForgotten() async throws {
        let w = try await Self.world(jobs: [Self.job("j1", "owner", "Wanted"), Self.job("j2", "owner", "Also")]) { w in
            for name in ["Stays", "Goes"] { try Self.album(w.config.library.appending(path: "Band - \(name)"), [name]) }
        }
        try await Self.phones(w) { owner, ola, _ async throws in
            try await owner.share(music: true, requests: true)
            try await ola.share(activity: true)
            for name in ["Stays", "Goes"] { try await ola.played(name, at: w.clock.now) }
            for id in ["j1", "j2"] { #expect(try await ola.status(.put, "social/requests/\(id)/vote") == .noContent) }
            let stays = try #require(try await owner.album("Stays")).id, goes = try #require(try await owner.album("Goes")).id
            #expect(try await owner.status(.delete, "jobs/j1") == .noContent)
            try FileManager.default.removeItem(at: w.config.library.appending(path: "Band - Goes"))

            func kept() throws -> String { try String(contentsOf: w.config.data.appending(path: "social.json"), encoding: .utf8) }
            let before = try kept()
            // In quotes, as the key it is: two letters can turn up in an album's id by chance.
            #expect(before.contains("\"j1\"") && before.contains(goes))
            await w.social.tidy(pipeline: w.pipeline)
            let after = try kept()
            #expect(!after.contains("\"j1\""))
            #expect(after.contains("\"j2\"") && after.contains(stays))
            // An album may be back within the week (the trash, a disk that wasn't there yet): only then is it forgotten.
            #expect(after.contains(goes))
            w.clock.advance(9 * 86400)
            await w.social.tidy(pipeline: w.pipeline)
            let later = try kept()
            #expect(!later.contains(goes) && later.contains(stays))
            #expect(try await owner.get(Job.self, "jobs/j2").votes == 1)
        }
    }
}
