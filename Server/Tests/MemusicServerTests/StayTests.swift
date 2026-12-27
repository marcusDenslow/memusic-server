import Foundation
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// What friends download leaves the server a week after it's on their phone, unless they keep it and may; and a playlist only goes so
/// far ahead of the phone it's for.
@Suite struct StayTests {
    static let day: Double = 86400

    // MARK: A playlist waits for its phone

    @Test func aPlaylistGoesOnlySoFarAhead() async throws {
        let s = try await SpaceTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        var jobs: [Job] = []
        for n in 1 ... 4 { jobs.append(await s.pipeline.add(try SpaceTests.offer("p\(n)", 4_000_000_000), alternates: [], playlist: "Long", importID: "i1", user: "Sam")) }
        let single = await s.pipeline.add(try SpaceTests.offer("single", 4_000_000_000), alternates: [], playlist: nil, user: "Sam")
        let owners = await s.pipeline.add(try SpaceTests.offer("own", 4_000_000_000), alternates: [], playlist: "Mine", importID: "i2", user: s.auth.owner)
        await s.pipeline.start()
        // Until the queue has been gone through, however busy the machine is.
        _ = await SpaceTests.until {
            let fetching = [await s.state(single).0, await s.state(jobs[0]).0, await s.state(owners).0].allSatisfy { $0 == .downloading }
            let held = await s.state(jobs[3]).1 == Held.phone
            return fetching && held
        }
        // The single goes first and counts; one song of the playlist still fits in 10 GB.
        #expect(await s.state(single).0 == .downloading)
        #expect(await s.state(jobs[0]).0 == .downloading)
        for job in jobs.dropFirst() {
            #expect(await s.state(job).0 == .queued)
            #expect(await s.state(job).1 == Held.phone)
        }
        #expect(await s.state(owners).0 == .downloading) // somebody else's playlist doesn't wait for Sam
        #expect(await s.pipeline.heldImports() == ["i1": Held.phone]) // so no more of it is looked for
        // It isn't about space: there's nothing to ask for.
        #expect(await s.desk.status("Sam").short == false)
        // One gone, the next goes.
        _ = await s.pipeline.cancel(single.id, for: nil)
        #expect(await SpaceTests.until { await s.state(jobs[1]).0 == .downloading })
        #expect(await s.state(jobs[2]).1 == Held.phone)
    }

    @Test func oneBigSongAloneStillComes() async throws {
        let s = try await SpaceTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let job = await s.pipeline.add(try SpaceTests.offer("huge", 40_000_000_000), alternates: [], playlist: "Long", importID: "i1", user: "Sam")
        await s.pipeline.start()
        #expect(await SpaceTests.until { await s.state(job).0 == .downloading })
    }

    /// The week counts from when it came to the phone, however old the file is.
    @Test func whatAPhoneHasDatesFromThen() async throws {
        guard FFmpeg.available else { return }
        let root = FileManager.default.temporaryDirectory.appending(path: "stay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        let wav = root.appending(path: "song.wav")
        try PlayNowTests.noise(wav, seed: 3)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -400 * Self.day)], ofItemAtPath: wav.path)
        let auth = try Auth(config: config), shop = SpaceTests.Shop(wav), pipeline = Pipeline(config: config, auth: auth, sources: [shop])
        _ = try await auth.addJoiner("Sam", priority: 0, device: "Sam's", from: "test")
        await pipeline.start()
        let candidate = Candidate(id: "One", source: "shop", kind: .song, title: "One", artist: "Tester", files: 1, bytes: shop.size, seconds: 4, format: "WAV",
                                  bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [], availability: .init(freeSlot: true, queue: 0, speed: 1_000_000))
        let job = await pipeline.add(try Offer(candidate: candidate, payload: "One"), alternates: [], playlist: nil, user: "Sam")
        let deadline = Date.now.addingTimeInterval(30)
        while Date.now < deadline, await pipeline.jobs(for: "Sam").first?.state != .ready { try await Task.sleep(for: .milliseconds(200)) }
        _ = await pipeline.delivered(job.id, for: "Sam")
        let folder = config.music.appending(path: "users/Sam")
        let file = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.first { $0.pathExtension == "wav" })
        let date = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        #expect(abs(date.timeIntervalSinceNow) < 60)
    }

    // MARK: Who keeps what

    /// `space` alone, on a server that's new or has fetched things before.
    private static func space(new: Bool, clock: JoinTests.Clock) async throws -> (Space, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "stay-\(UUID().uuidString)")
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_NAME": "Test"])
        try config.prepare()
        if !new { try Data("[]".utf8).write(to: config.data.appending(path: "jobs.json")) }
        let auth = try Auth(config: config)
        _ = try await auth.newCode(urls: [], user: "Sam", priority: nil, days: 7)
        return (Space(config: config, auth: auth, disk: { (500_000_000_000, 1_000_000_000_000) }, now: { clock.now }), root)
    }

    @Test func aNewServerKeepsNothingAndAnOldOneEverythingUntilDecided() async throws {
        let clock = JoinTests.Clock()
        let (new, a) = try await Self.space(new: true, clock: clock), (old, b) = try await Self.space(new: false, clock: clock)
        defer { for root in [a, b] { try? FileManager.default.removeItem(at: root) } }
        #expect(await new.friends == false)
        #expect(await !new.may("Sam"))
        #expect(await new.leaves("Sam") == nil) // their phone hasn't heard
        await new.tell("Sam")
        #expect(await new.leaves("Sam") == clock.now)

        await old.tell("Sam")
        #expect(await old.friends == nil)
        #expect(await old.may("Sam"))
        #expect(await old.stays("Sam"))
        #expect(await old.leaves("Sam") == nil)
        // Decided, the week starts then, not when their phone first heard of it.
        clock.advance(30 * Self.day)
        await old.setFriends(false)
        #expect(await old.leaves("Sam") == clock.now)
        // They may: it's up to them, and they haven't said so.
        clock.advance(Self.day)
        await old.setFriends(true)
        #expect(await !old.stays("Sam"))
        await old.want("Sam", stays: true)
        #expect(await old.stays("Sam"))
        #expect(await old.leaves("Sam") == nil)
        clock.advance(Self.day)
        await old.want("Sam", stays: false)
        #expect(await old.leaves("Sam") == clock.now)
    }

    @Test func askingOnceInAWhile() async throws {
        let s = try await SpaceTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        await s.space.setFriends(false)
        await s.space.setEach(5_000_000_000)
        #expect(await s.space.limit(for: "Sam") == nil) // nothing to divide
        await #expect(throws: Refusal.self) { try await s.desk.setStay("Sam", true) }
        #expect(try await s.desk.askToStay("Sam", note: "For my car").asked != nil)
        _ = try await s.desk.askToStay("Sam", note: "Again") // still the first one
        let asks = await s.desk.stayAsks()
        #expect(asks.count == 1 && asks[0].note == "For my car")
        #expect(await s.desk.answerStay(asks[0].id, false))
        #expect(await !s.desk.answerStay(asks[0].id, true)) // answered
        await #expect(throws: Refusal.self) { try await s.desk.askToStay("Sam", note: nil) }
        s.clock.advance(6 * Self.day)
        await #expect(throws: Refusal.self) { try await s.desk.askToStay("Sam", note: nil) }
        s.clock.advance(1.1 * Self.day)
        #expect(try await s.desk.askToStay("Sam", note: nil).asked != nil)
        // Yes: it stays without another word, for them alone, and their amount counts.
        #expect(await s.desk.answerStay(await s.desk.stayAsks()[0].id, true))
        #expect(await s.desk.stay("Sam").on)
        #expect(await s.space.limit(for: "Sam") == 5_000_000_000)
        #expect(await s.desk.stayRule().people == ["Sam"])
        #expect(await s.desk.stayRule().friends == false)
    }

    @Test func aYesForEveryoneIsNoExceptionForWhoAsked() async throws {
        let s = try await SpaceTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        await s.space.setFriends(false)
        _ = try await s.desk.askToStay("Sam", note: nil)
        _ = await s.desk.setStayRule(true)
        #expect(await s.desk.stay("Sam").on)
        #expect(await s.desk.stayAsks().isEmpty)
        let off = await s.desk.setStayRule(false)
        #expect(off.people.isEmpty)
        #expect(await !s.desk.stay("Sam").allowed)
    }

    @Test func overTheNetwork() async throws {
        let s = try await SpaceTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        await s.space.setFriends(false)
        try s.has(1000)
        try await s.app().test(.router) { client in
            func ask(_ method: HTTPRequest.Method, _ path: String, _ token: String, _ body: String? = nil) async throws -> (HTTPResponse.Status, Data) {
                try await client.execute(uri: path, method: method, headers: [.authorization: "Bearer \(token)"], body: body.map { ByteBuffer(string: $0) }) { ($0.status, Data(buffer: $0.body)) }
            }
            let mine = try JSONDecoder().decode(StayStatus.self, from: try await ask(.get, "/v1/me/stay", s.sam).1)
            #expect(!mine.allowed && !mine.on && mine.leaving == 1000)
            #expect(try await ask(.put, "/v1/me/stay", s.sam, #"{"on":true}"#).0 == .forbidden)
            #expect(try await ask(.get, "/v1/owner/stay", s.sam).0 == .forbidden)
            #expect(try await ask(.put, "/v1/owner/stay", s.sam, #"{"on":true}"#).0 == .forbidden)
            #expect(try await ask(.get, "/v1/owner/stay/asks", s.sam).0 == .forbidden)
            #expect(try await ask(.post, "/v1/me/stay/ask", s.sam, "{}").0 == .ok)
            let asks = try JSONDecoder().decode([StayAsk].self, from: try await ask(.get, "/v1/owner/stay/asks", s.owner).1)
            #expect(try await ask(.post, "/v1/owner/stay/asks/\(asks[0].id)/allow", s.sam).0 == .forbidden)
            #expect(try await ask(.post, "/v1/owner/stay/asks/\(asks[0].id)/allow", s.owner).0 == .noContent)
            #expect(try JSONDecoder().decode(StayStatus.self, from: try await ask(.get, "/v1/me/stay", s.sam).1).on)
            #expect(try await ask(.put, "/v1/owner/users/Sam/stay", s.owner, #"{"on":false}"#).0 == .ok)
            #expect(try JSONDecoder().decode(StayStatus.self, from: try await ask(.get, "/v1/me/stay", s.sam).1).allowed == false)
        }
    }

    // MARK: Clearing

    struct Setup {
        let config: ServerConfig, auth: Auth, space: Space, catalog: Catalog, importer: Importer, trash: Trash, clearing: Clearing, root: URL
        let disk: SpaceTests.Disk

        func song(_ path: String, at when: Double, seed: UInt64) throws {
            let url = config.music.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PlayNowTests.noise(url, seconds: 1, seed: seed)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: when)], ofItemAtPath: url.path)
        }

        func has(_ path: String) -> Bool { FileManager.default.fileExists(atPath: config.music.appending(path: path).path) }

        /// Songs and folders in the trash.
        var thrown: Int { (try? FileManager.default.contentsOfDirectory(atPath: config.music.appending(path: ".trash").path))?.count ?? 0 }
    }

    static let t0: Double = 1_800_000_000

    /// Sam (told at t0) and Kim keep nothing; Lee keeps theirs.
    static func setup(_ clock: JoinTests.Clock, sent: [SongName] = []) async throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appending(path: "clearing-\(UUID().uuidString)")
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.appending(path: "data").path, "MEMUSIC_MUSIC": root.appending(path: "music").path])
        try config.prepare()
        let auth = try Auth(config: config), disk = SpaceTests.Disk()
        for name in ["Sam", "Kim", "Lee"] { _ = try await auth.newCode(urls: [], user: name, priority: nil, days: 7) }
        let space = Space(config: config, auth: auth, disk: { (disk.free, 1_000_000_000_000) }, now: { clock.now })
        #expect(clock.now == t0)
        await space.setFriends(true)
        await space.want("Lee", stays: true)
        for name in ["Sam", "Lee"] { await space.tell(name) }
        let pipeline = Pipeline(config: config, auth: auth, sources: [], space: space)
        let importer = Importer(config: config, auth: auth, searches: Searches(sources: []), pipeline: pipeline)
        let catalog = Catalog(config: config), trash = Trash(config: config), social = Social(config: config, auth: auth)
        return Setup(config: config, auth: auth, space: space, catalog: catalog, importer: importer, trash: trash,
                     clearing: Clearing(space: space, auth: auth, catalog: catalog, importer: importer, trash: trash, social: social, waiting: { sent }), root: root, disk: disk)
    }

    @Test func leavesAWeekAfterItCame() async throws {
        guard FFmpeg.available else { return } // the songs' facts come from ffprobe
        let clock = JoinTests.Clock(), s = try await Self.setup(clock)
        defer { try? FileManager.default.removeItem(at: s.root) }
        try s.song("users/Sam/Songs/Old.wav", at: Self.t0 - 90 * Self.day, seed: 1) // from before
        try s.song("users/Sam/Band - Record/One.wav", at: Self.t0 + 5 * Self.day, seed: 2)
        try s.song("users/Kim/Songs/Untold.wav", at: Self.t0 - 90 * Self.day, seed: 3) // an old app: never heard of it
        try s.song("users/Lee/Songs/Kept.wav", at: Self.t0 - 90 * Self.day, seed: 4)
        try s.song("library/Songs/Owner.wav", at: Self.t0 - 90 * Self.day, seed: 5)
        await s.clearing.sweep(now: Self.t0 + 6.9 * Self.day)
        #expect(s.has("users/Sam/Songs/Old.wav")) // a week from when they were told, however old it is
        await s.clearing.sweep(now: Self.t0 + 7.1 * Self.day)
        #expect(!s.has("users/Sam/Songs/Old.wav"))
        #expect(s.has("users/Sam/Band - Record/One.wav"))
        #expect(s.thrown == 1) // in the trash for another week
        await s.clearing.sweep(now: Self.t0 + 12.1 * Self.day)
        #expect(!s.has("users/Sam/Band - Record"))
        #expect(s.has("users/Kim/Songs/Untold.wav") && s.has("users/Lee/Songs/Kept.wav") && s.has("library/Songs/Owner.wav"))
    }

    @Test func staysForAPlaylistOfSomebodyWhoKeepsTheirs() async throws {
        guard FFmpeg.available else { return }
        let clock = JoinTests.Clock(), s = try await Self.setup(clock)
        defer { try? FileManager.default.removeItem(at: s.root) }
        try s.song("users/Sam/Songs/Mine.wav", at: Self.t0 - Self.day, seed: 1)
        // Sam's own playlist doesn't hold on to it: the phone has it.
        _ = await s.importer.add(ImportRequest(playlist: "Mix", quality: .efficient, tracks: [ImportTrack(title: "Mine", artist: "", album: nil, seconds: nil, isrc: nil)]), user: "Sam")
        await s.clearing.sweep(now: Self.t0 + 8 * Self.day)
        #expect(!s.has("users/Sam/Songs/Mine.wav"))
    }

    @Test func aSongSentToAFriendStaysUntilItsHeard() async throws {
        guard FFmpeg.available else { return }
        let clock = JoinTests.Clock(), s = try await Self.setup(clock, sent: [SongName(title: "Sent", artist: nil)])
        defer { try? FileManager.default.removeItem(at: s.root) }
        for (i, name) in ["Sent", "Other"].enumerated() { try s.song("users/Sam/Songs/\(name).wav", at: Self.t0 - Self.day, seed: UInt64(i + 1)) }
        await s.clearing.sweep(now: Self.t0 + 8 * Self.day)
        #expect(s.has("users/Sam/Songs/Sent.wav") && !s.has("users/Sam/Songs/Other.wav"))
    }

    @Test func soonerWhenTheDiskIsNearlyFull() async throws {
        guard FFmpeg.available else { return }
        let clock = JoinTests.Clock(), s = try await Self.setup(clock)
        defer { try? FileManager.default.removeItem(at: s.root) }
        try s.song("users/Sam/Songs/Before.wav", at: Self.t0 - Self.day, seed: 1)
        try s.song("users/Sam/Songs/First.wav", at: Self.t0 + 3600, seed: 2)
        try s.song("users/Sam/Songs/Second.wav", at: Self.t0 + 7200, seed: 3)
        await s.clearing.sweep(now: Self.t0 + Self.day)
        #expect(s.has("users/Sam/Songs/First.wav")) // there's room
        let size = try #require(try FileManager.default.attributesOfItem(atPath: s.config.music.appending(path: "users/Sam/Songs/First.wav").path)[.size] as? NSNumber).int64Value
        // 10 GB are always kept free, and it starts at 20. Short by one song here.
        s.disk.free = 30_000_000_000 - size
        #expect(await s.space.shortBy == nil)
        s.disk.free = 19_000_000_000
        #expect(await s.space.shortBy == 11_000_000_000)
        await s.clearing.sweep(now: Self.t0 + Self.day)
        #expect(!s.has("users/Sam/Songs/First.wav") && !s.has("users/Sam/Songs/Second.wav"))
        #expect(s.has("users/Sam/Songs/Before.wav")) // they were promised a week for that
        #expect(s.thrown == 0) // the trash would take as much room
    }
}
