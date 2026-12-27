import Foundation
import Hummingbird
import HummingbirdTesting
import NIOCore
@testable import MemusicServer
import MeMusicCore
import Testing

/// How much of the disk people may use (`Space`): the room that's always kept free, everyone's amount, and asking for more.
@Suite struct SpaceTests {
    /// Never finishes what it starts, so what runs and what waits stays put.
    actor Endless: Source {
        nonisolated let id = "endless"
        nonisolated let name = "Endless"
        nonisolated let archivesDeliveries = true
        private(set) var asked: [String] = []
        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> { AsyncThrowingStream { $0.finish() } }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async {}
        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            asked.append(offer.candidate.id)
            try await Task.sleep(for: .seconds(600))
        }
    }

    final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int64 = 500_000_000_000
        var free: Int64 { get { lock.withLock { left } } set { lock.withLock { left = newValue } } }
    }

    struct Server {
        let config: ServerConfig, auth: Auth, source: Endless, disk: Disk, space: Space, pipeline: Pipeline, importer: Importer, desk: SpaceDesk, root: URL
        let clock: JoinTests.Clock
        let sam: String, owner: String

        func app() -> some ApplicationProtocol {
            let router = MemusicServer.routes(
                config: config, auth: auth, sources: [source], searches: Searches(sources: [source]), pipeline: pipeline, importer: importer,
                upgrader: Upgrader(config: config, auth: auth, searches: Searches(sources: []), pipeline: pipeline),
                catalog: Catalog(config: config, shelf: pipeline.shelf, provenance: pipeline.provenance), backups: Backups(config: config),
                trash: Trash(config: config), joins: Joins(config: config, auth: auth, notifier: nil))
            return Application(router: router)
        }

        /// Sam has this much on the server already.
        func has(_ bytes: Int) throws {
            let folder = config.music.appending(path: "users/Sam/Songs")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: bytes).write(to: folder.appending(path: "had.flac"))
        }

        func state(_ job: Job) async -> (Job.State?, String?) {
            let j = await pipeline.job(job.id, for: nil)
            return (j?.state, j?.held)
        }
    }

    static func server() async throws -> Server {
        let root = FileManager.default.temporaryDirectory.appending(path: "space-\(UUID().uuidString)")
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_NAME": "Test"])
        try config.prepare()
        let auth = try Auth(config: config), source = Endless(), disk = Disk(), clock = JoinTests.Clock()
        let owner = try await auth.pair(code: try await auth.newCode(urls: [], user: nil, priority: nil, days: nil).code, device: "Owner's", from: nil)
        let sam = try await auth.addJoiner("Sam", priority: 0, device: "Sam's", from: "test")
        let space = Space(config: config, auth: auth, disk: { (disk.free, 1_000_000_000_000) }, now: { clock.now })
        // Amounts are for those who keep music here.
        await space.setFriends(true)
        await space.want("Sam", stays: true)
        let pipeline = Pipeline(config: config, auth: auth, sources: [source], space: space)
        let searches = Searches(sources: [source])
        let importer = Importer(config: config, auth: auth, searches: searches, pipeline: pipeline)
        let desk = SpaceDesk(space: space, auth: auth, pipeline: pipeline, importer: importer, notifier: Notifier(auth: auth, config: config))
        return Server(config: config, auth: auth, source: source, disk: disk, space: space, pipeline: pipeline, importer: importer, desk: desk,
                      root: root, clock: clock, sam: sam, owner: owner)
    }

    static func offer(_ id: String, _ bytes: Int64) throws -> Offer {
        try Offer(candidate: Candidate(id: id, source: "endless", kind: .song, title: id, artist: "Tester", files: 1, bytes: bytes,
                                       seconds: 200, format: "FLAC", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [],
                                       availability: Candidate.Availability(freeSlot: true, queue: 0, speed: 1_000_000)), payload: "x")
    }

    static func until(_ what: () async -> Bool) async -> Bool {
        let deadline = Date.now.addingTimeInterval(12)
        while Date.now < deadline { if await what() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
        return false
    }

    @Test func nobodyHasALimitUntilTheOwnerSaysSo() async throws {
        let s = try await Self.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        #expect(await s.space.limit(for: "Sam") == nil)
        await s.space.setEach(25)
        #expect(await s.space.limit(for: "Sam") == 25)
        #expect(await s.space.limit(for: s.auth.owner) == nil)
        await s.space.set("Sam", SpaceChange(bytes: 60))
        #expect(await s.space.limit(for: "Sam") == 60)
        await s.space.set("Sam", SpaceChange(bytes: nil))
        #expect(await s.space.limit(for: "Sam") == nil)
        await s.space.set("Sam", SpaceChange(bytes: nil, usual: true))
        #expect(await s.space.limit(for: "Sam") == 25)
        // And after a restart.
        let again = Space(config: s.config, auth: s.auth)
        #expect(await again.limit(for: "Sam") == 25)
    }

    @Test func whatFitsComesAndTheRestWaits() async throws {
        let s = try await Self.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        try s.has(400)
        await s.space.setEach(1000)
        let fits = await s.pipeline.add(try Self.offer("fits", 500), alternates: [], playlist: nil, user: "Sam")
        let big = await s.pipeline.add(try Self.offer("big", 200), alternates: [], playlist: nil, user: "Sam")
        let owners = await s.pipeline.add(try Self.offer("owners", 5000), alternates: [], playlist: nil, user: await s.auth.owner)
        await s.pipeline.start()
        #expect(await Self.until { let why = await s.state(big).1; let asked = await s.source.asked; return why == Held.space && asked.count == 2 })
        #expect(await s.state(fits).0 == .downloading)
        #expect(await s.state(owners).0 == .downloading)
        let status = await s.desk.status("Sam")
        #expect(status.used == 900 && status.limit == 1000 && status.short && status.need == SpaceNeed(songs: 1, likely: 200, most: 200))

        // Stopping something of theirs makes room: the other goes on by itself.
        _ = await s.pipeline.cancel(fits.id, for: "Sam")
        #expect(await Self.until { await s.state(big).0 == .downloading })
        #expect(await s.state(big).1 == nil)
    }

    @Test func allowingCoversWhatWasAskedForAndNothingLater() async throws {
        let s = try await Self.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        await s.space.setEach(1000)
        let big = await s.pipeline.add(try Self.offer("big", 3000), alternates: [], playlist: nil, user: "Sam")
        await s.pipeline.start()
        #expect(await Self.until { await s.state(big).1 == Held.space })
        let asked = try await s.desk.ask("Sam", note: "  For the party  ")
        #expect(asked.asked != nil)
        // Asked twice is one request.
        _ = try await s.desk.ask("Sam", note: nil)
        let asks = await s.desk.asks()
        #expect(asks.count == 1)
        let ask = try #require(asks.first)
        #expect(ask.note == "For the party" && ask.what == "big" && ask.need.likely == 3000 && ask.limit == 1000)

        let later = await s.pipeline.add(try Self.offer("later", 2000), alternates: [], playlist: nil, user: "Sam")
        #expect(await s.desk.allow(ask.id))
        #expect(await !s.desk.allow(ask.id))
        #expect(await Self.until { let now = await s.state(big).0; let next = await s.state(later).1; return now == .downloading && next == Held.space })
        #expect(await s.desk.asks().isEmpty)
        // What it came to is theirs, on top of what they had.
        await s.space.filed(2800, for: "Sam", allowed: true)
        #expect(await s.space.limit(for: "Sam") == 3800)
    }

    @Test func aNoHoldsForADayAndAnAmountAnswersToo() async throws {
        let s = try await Self.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        await s.space.setEach(1000)
        // Nothing waiting: nothing to ask for.
        await #expect(throws: Refusal.self) { try await s.desk.ask("Sam", note: nil) }
        let big = await s.pipeline.add(try Self.offer("big", 3000), alternates: [], playlist: nil, user: "Sam")
        _ = try await s.desk.ask("Sam", note: nil)
        #expect(await s.desk.deny(try #require(await s.desk.asks().first).id))
        #expect(await s.desk.status("Sam").again != nil)
        await #expect(throws: Refusal.self) { try await s.desk.ask("Sam", note: nil) }
        s.clock.advance(Space.patience + 1)
        _ = try await s.desk.ask("Sam", note: nil)
        await s.desk.set("Sam", SpaceChange(bytes: 50_000))
        #expect(await s.desk.asks().isEmpty)
        await s.pipeline.start()
        #expect(await Self.until { await s.state(big).0 == .downloading })
    }

    @Test func aFullDiskHoldsEveryoneAndLetsGo() async throws {
        let s = try await Self.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        s.disk.free = 9_000_000_000
        #expect(await s.space.low)
        let sams = await s.pipeline.add(try Self.offer("sams", 100), alternates: [], playlist: nil, user: "Sam")
        let owners = await s.pipeline.add(try Self.offer("owners", 100), alternates: [], playlist: nil, user: await s.auth.owner)
        await s.pipeline.start()
        #expect(await Self.until { let a = await s.state(sams).1; let b = await s.state(owners).1; return a == Held.disk && b == Held.disk })
        #expect(await s.source.asked.isEmpty)
        // The owner hears of it once.
        #expect(await Self.until { await !s.space.tellAboutDisk(waiting: true) })
        s.disk.free = 50_000_000_000
        #expect(await Self.until { await s.source.asked.count == 2 })
    }

    @Test func aPlaylistCountsBeforeItsSongsAreFound() async throws {
        let s = try await Self.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        await s.space.setEach(1_000_000_000)
        let tracks = (0 ..< 100).map { ImportTrack(title: "Song \($0)", artist: "A", album: nil, seconds: $0 == 0 ? nil : 200, isrc: nil) }
        let status = await s.importer.add(ImportRequest(playlist: "Road", quality: .efficient, tracks: tracks), user: "Sam")
        let mine = await s.desk.status("Sam")
        let need = try #require(mine.need)
        #expect(mine.short)
        #expect(need.likely == SpaceEstimate.bytes(seconds: 20020, .efficient) && need.most == SpaceEstimate.bytes(seconds: 20020, .highest))
        _ = try await s.desk.ask("Sam", note: nil)
        let ask = try #require(await s.desk.asks().first)
        #expect(ask.what == "Road" && ask.others == 0 && ask.need.songs == 100)
        // Stopped: nobody needs an answer any more.
        _ = await s.importer.remove(status.id, for: "Sam")
        #expect(await s.desk.asks().isEmpty)
    }

    @Test func onlyTheOwnerSetsAndAnswers() async throws {
        let s = try await Self.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        try await s.app().test(.router) { client in
            func ask(_ method: HTTPRequest.Method, _ path: String, _ token: String, _ body: String? = nil) async throws -> HTTPResponse.Status {
                try await client.execute(uri: path, method: method, headers: [.authorization: "Bearer \(token)", .contentType: "application/json"],
                                         body: body.map { ByteBuffer(string: $0) }).status
            }
            #expect(try await ask(.get, "/v1/owner/space", s.sam) == .forbidden)
            #expect(try await ask(.put, "/v1/owner/space", s.sam, #"{"bytes":5}"#) == .forbidden)
            #expect(try await ask(.put, "/v1/owner/users/Sam/space", s.sam, #"{}"#) == .forbidden)
            #expect(try await ask(.get, "/v1/owner/space/asks", s.sam) == .forbidden)
            #expect(try await ask(.post, "/v1/owner/space/asks/x/allow", s.sam) == .forbidden)
            #expect(try await ask(.post, "/v1/owner/space/asks/x/deny", s.sam) == .forbidden)
            #expect(try await ask(.get, "/v1/me/space", s.sam) == .ok)
            #expect(try await ask(.put, "/v1/owner/space", s.owner, #"{"bytes":-5}"#) == .badRequest)
            #expect(try await ask(.put, "/v1/owner/space", s.owner, #"{"bytes":1000}"#) == .ok)
            #expect(try await ask(.put, "/v1/owner/users/Nobody/space", s.owner, #"{"bytes":1000}"#) == .notFound)
            _ = await s.pipeline.add(try Self.offer("big", 3000), alternates: [], playlist: nil, user: "Sam")
            #expect(try await ask(.post, "/v1/me/space/ask", s.sam, #"{"note":"please"}"#) == .ok)
            let id = try #require(await s.desk.asks().first).id
            #expect(try await ask(.post, "/v1/owner/space/asks/\(id)/allow", s.owner) == .noContent)
            #expect(try await ask(.post, "/v1/owner/space/asks/\(id)/allow", s.owner) == .notFound)
        }
    }

    /// Has any song it's asked for, and hands it over at once.
    actor Shop: Source {
        nonisolated let id = "shop"
        nonisolated let name = "Shop"
        nonisolated let archivesDeliveries = true
        let wav: URL
        let size: Int64
        init(_ wav: URL) { (self.wav, size) = (wav, Int64((try? wav.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)) }
        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
            AsyncThrowingStream { out in
                let title = query.replacingOccurrences(of: "Tester ", with: "")
                let candidate = Candidate(id: title, source: "shop", kind: .song, title: title, artist: "Tester", files: 1, bytes: size,
                                          seconds: 4, format: "WAV", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [],
                                          availability: .init(freeSlot: true, queue: 0, speed: 1_000_000))
                if let offer = try? Offer(candidate: candidate, payload: title) { out.yield(SourceResults(offers: [offer], answered: 1)) }
                out.finish()
            }
        }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async {}
        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            try FileManager.default.copyItem(at: wav, to: directory.appending(path: "\(offer.candidate.title).wav"))
        }
    }

    /// The whole way: a playlist of four with room for two. Two come and the rest waits, the owner allows it, all four come,
    /// and they have exactly that much more.
    @Test func aPlaylistRunsOutOfSpaceAndIsAllowed() async throws {
        guard FFmpeg.available else { return }
        let root = FileManager.default.temporaryDirectory.appending(path: "space-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        let wav = root.appending(path: "song.wav")
        try PlayNowTests.noise(wav, seed: 3)
        let shop = Shop(wav), auth = try Auth(config: config)
        _ = try await auth.addJoiner("Sam", priority: 0, device: "Sam's", from: "test")
        let searches = Searches(sources: [shop]), pipeline = Pipeline(config: config, auth: auth, sources: [shop])
        let importer = Importer(config: config, auth: auth, searches: searches, pipeline: pipeline)
        let desk = SpaceDesk(space: pipeline.space, auth: auth, pipeline: pipeline, importer: importer, notifier: Notifier(auth: auth, config: config))
        let limit = shop.size * 5 / 2
        // They keep their music here, so there's an amount to run out of.
        await pipeline.space.setFriends(true)
        await pipeline.space.want("Sam", stays: true)
        await pipeline.space.setEach(limit)
        await pipeline.start()
        let tracks = ["One", "Two", "Three", "Four"].map { ImportTrack(title: $0, artist: "Tester", album: nil, seconds: 4, isrc: nil) }
        let id = await importer.add(ImportRequest(playlist: "Road", quality: .efficient, tracks: tracks), user: "Sam").id
        func ready() async -> Int { await pipeline.jobs(for: "Sam").count { $0.state == .ready } }
        func far(_ what: () async -> Bool) async -> Bool {
            let deadline = Date.now.addingTimeInterval(45)
            while Date.now < deadline { if await what() { return true }; try? await Task.sleep(for: .milliseconds(200)) }
            return false
        }

        #expect(await far { let held = await importer.list(for: "Sam").first?.held; let two = await ready(); return held == Held.space && two == 2 })
        // It stopped looking: the fourth hasn't been asked for.
        try await Task.sleep(for: .seconds(4))
        #expect(await importer.list(for: "Sam").first?.searched == 3)
        _ = try await desk.ask("Sam", note: nil)
        let ask = try #require(await desk.asks().first)
        #expect(ask.what == "Road" && ask.others == 0 && ask.need.songs == 2)
        #expect(await desk.allow(ask.id))
        #expect(await far { await ready() == 4 })
        for job in await pipeline.jobs(for: "Sam") { #expect(await pipeline.delivered(job.id, for: "Sam")) }
        let after = await desk.status("Sam")
        #expect(after.used == shop.size * 4 && after.limit == limit + shop.size * 2)
        #expect(await importer.detail(id, for: "Sam")?.done == true)
    }
}
