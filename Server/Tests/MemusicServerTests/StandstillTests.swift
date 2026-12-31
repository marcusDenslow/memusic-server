import Foundation
@testable import MemusicServer
import MeMusicCore
import Testing

/// What used to lose a request or somebody's music: a source that's away for a moment, two requests for one copy, two songs with
/// the same file name, and a server that has only just started.
@Suite struct StandstillTests {
    /// Fails while it's away, and hands out a small file per copy once it's back. Counts what it's doing at once.
    actor Moody: Source {
        nonisolated let id = "slow"
        nonisolated let name = "Moody"
        nonisolated let archivesDeliveries = true
        private(set) var asked: [String] = []
        private(set) var most: [String: Int] = [:]
        private var now: [String: Int] = [:]
        var ready: Bool
        let takes: Duration

        init(ready: Bool = true, takes: Duration = .zero) { (self.ready, self.takes) = (ready, takes) }
        func comeBack() { ready = true }

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: ready) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
            AsyncThrowingStream { out in
                Task {
                    if await self.ready { out.finish() } else { out.finish(throwing: FetchFailure("away")) }
                }
            }
        }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async {}

        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            let id = offer.candidate.id
            asked.append(id)
            guard ready else { throw FetchFailure("Couldn't ask for it") }
            now[id, default: 0] += 1
            most[id] = max(most[id] ?? 0, now[id]!)
            defer { now[id]! -= 1 }
            try await Task.sleep(for: takes)
            throw FetchFailure("That's all this one does")
        }
    }

    private func room() throws -> (URL, ServerConfig) {
        let root = FileManager.default.temporaryDirectory.appending(path: "standstill-\(UUID().uuidString)")
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        return (root, config)
    }

    private func until(_ seconds: Double = 15, _ done: () async -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline, !(await done()) { try await Task.sleep(for: .milliseconds(100)) }
    }

    @Test func aSourceThatsAwayDoesntUseUpTheCopies() async throws {
        let (root, config) = try room()
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = try Auth(config: config), source = Moody(ready: false)
        var pacing = Pipeline.Pacing()
        pacing.away = 0.3
        let pipeline = Pipeline(config: config, auth: auth, sources: [source], space: Space(config: config, auth: auth), pacing: pacing)
        await pipeline.start()
        let job = await pipeline.add(try RetryTests.offer("one"), alternates: [try RetryTests.offer("two")], playlist: nil, user: await auth.owner)

        try await until { await source.asked.count >= 2 }
        #expect(Set(await source.asked) == ["one"])
        let waiting = await pipeline.job(job.id, for: nil)
        #expect(waiting?.attempt == 1)
        #expect(waiting?.isActive == true)

        // Back, and this copy fails for a reason of its own: now it's the next one's turn.
        await source.comeBack()
        try await until { await source.asked.contains("two") }
        #expect(await source.asked.last == "two")
    }

    @Test func twoRequestsForOneCopyTakeTurns() async throws {
        let (root, config) = try room()
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = try Auth(config: config), source = Moody(takes: .milliseconds(1500))
        let pipeline = Pipeline(config: config, auth: auth, sources: [source])
        await pipeline.start()
        for _ in 0 ..< 2 { _ = await pipeline.add(try RetryTests.offer("same"), alternates: [], playlist: nil, user: await auth.owner) }
        try await until { await source.asked.count == 2 }
        #expect(await source.asked == ["same", "same"])
        #expect(await source.most["same"] == 1)
    }

    /// Two songs, both "Intro.wav", for the owner and for a friend: the server keeps both of each.
    @Test(arguments: [true, false]) func twoSongsWithOneFileNameBothStay(owners: Bool) async throws {
        guard FFmpeg.available else { return }
        let (root, config) = try room()
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = try Auth(config: config), user = owners ? await auth.owner : "Sam"
        if !owners { _ = try await auth.addJoiner("Sam", priority: 0, device: "Sam's", from: "test") }
        for seed in [1, 2] {
            let wav = root.appending(path: "\(seed).wav")
            try PlayNowTests.noise(wav, seed: UInt64(seed))
            // Another song, so another size.
            if seed == 2 { try Data(contentsOf: wav).dropLast(4000).write(to: wav) }
            let shop = SpaceTests.Shop(wav), pipeline = Pipeline(config: config, auth: auth, sources: [shop])
            await pipeline.start()
            let candidate = Candidate(id: "Intro\(seed)", source: "shop", kind: .song, title: "Intro", artist: "Artist \(seed)", files: 1, bytes: shop.size, seconds: 4,
                                      format: "WAV", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [], availability: .init(freeSlot: true, queue: 0, speed: 1_000_000))
            let job = await pipeline.add(try Offer(candidate: candidate, payload: "Intro"), alternates: [], playlist: nil, user: user)
            try await until(30) { await pipeline.job(job.id, for: nil)?.state == .ready }
            #expect(await pipeline.delivered(job.id, for: user))
        }
        let songs = (owners ? config.library : config.music.appending(path: "users/Sam")).appending(path: "Songs")
        #expect(try FileManager.default.contentsOfDirectory(atPath: songs.path).filter { $0.hasSuffix(".wav") }.count == 2)
    }

    @Test func aSearchNobodyCouldAnswerIsntNotFound() async throws {
        let (root, config) = try room()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = Moody(ready: false), finder = SongFinder(searches: Searches(sources: [source]), auth: try Auth(config: config))
        let song = ImportTrack(title: "Alison", artist: "Slowdive", album: nil, seconds: 230, isrc: nil)
        await #expect(throws: NobodyLooked.self) { try await finder.match(song, quality: .efficient, own: false, lower: nil) }
        await source.comeBack()
        #expect(try await finder.match(song, quality: .efficient, own: false, lower: nil) == nil)
    }

    /// Finds nothing, and refuses a search without one word longer than a letter.
    actor Picky: Source {
        nonisolated let id = "picky"
        nonisolated let name = "Picky"
        nonisolated let archivesDeliveries = true
        private(set) var asked: [String] = []

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        private func ask(_ query: String) throws {
            asked.append(query)
            guard query.split(separator: " ").contains(where: { $0.count > 1 }) else { throw FetchFailure("refused") }
        }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
            AsyncThrowingStream { out in
                Task {
                    do { try await self.ask(query); out.finish() } catch { out.finish(throwing: error) }
                }
            }
        }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async {}
        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws { throw FetchFailure("no") }
    }

    /// One song called "2.P.I.G." kept a whole playlist waiting: its title alone was refused, which looked like nobody being there.
    @Test func aTitleOfSingleLettersIsNotFoundAndDoesntHoldUpTheRest() async throws {
        let (root, config) = try room()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = Picky(), finder = SongFinder(searches: Searches(sources: [source]), auth: try Auth(config: config))
        let song = ImportTrack(title: "2.P.I.G.", artist: "Larry June, The Alchemist", album: "Spiral Staircases", seconds: 222, isrc: nil)
        #expect(try await finder.match(song, quality: .efficient, own: false, lower: nil) == nil)
        #expect(await source.asked == ["Larry June 2 P I G", "2 P I G Spiral Staircases"])
        #expect(Importer.searches(["X", "2.P.I.G.", "", "A Song"]) == ["A Song"])
    }
}
