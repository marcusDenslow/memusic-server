import Foundation
@testable import MemusicServer
import MeMusicCore
import Testing

/// Copies that wait for their source or crawl: they don't hold up the rest, and give way to another copy if there is one.
/// Twelve such songs out of 223 once took 71% of the time everybody's downloads had.
@Suite struct PacingTests {
    /// What a copy does is in its name: "wait…" never sends anything, "crawl…" sends a little and stops, "move…" has begun
    /// and keeps coming, "done…" is in at once.
    actor Sharers: Source {
        nonisolated let id = "sharers"
        nonisolated let name = "Sharers"
        nonisolated let archivesDeliveries = true
        private(set) var asked: [String] = []
        private(set) var letGo: [String] = []
        /// The test is over: whatever is still coming stops.
        private var over = false
        func stop() { over = true }

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> { AsyncThrowingStream { $0.finish() } }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async { letGo.append(offer.candidate.id) }

        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            let id = offer.candidate.id
            asked.append(id)
            if id.hasPrefix("done") {
                await report(.progress(fraction: 1, speed: nil, eta: nil, place: nil))
                try Data("not music".utf8).write(to: directory.appending(path: "song.flac"))
                return
            }
            if id.hasPrefix("crawl") { await report(.progress(fraction: 0.05, speed: 10, eta: nil, place: nil)) }
            if id.hasPrefix("move") {
                for n in 1 ... 600 where !over {
                    await report(.progress(fraction: Double(n) / 600, speed: nil, eta: nil, place: nil))
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            try await Task.sleep(for: .seconds(60))
        }
    }

    static func offer(_ id: String) throws -> Offer {
        try Offer(candidate: Candidate(id: id, source: "sharers", kind: .song, title: id, artist: "Tester", files: 1, bytes: 30_000_000,
                                       seconds: 200, format: "FLAC", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [],
                                       availability: Candidate.Availability(freeSlot: true, queue: 0, speed: 1_000_000)), payload: "x")
    }

    /// Runs a pipeline with an import's songs in it, each the copies in `songs`, best first.
    static func run(_ songs: [[String]], pacing: Pipeline.Pacing, _ body: (Pipeline, Sharers) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "pacing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        let auth = try Auth(config: config), source = Sharers()
        let pipeline = Pipeline(config: config, auth: auth, sources: [source], space: Space(config: config, auth: auth), pacing: pacing)
        for song in songs {
            let copies = try song.map(Self.offer)
            _ = await pipeline.add(copies[0], alternates: Array(copies.dropFirst()), playlist: nil, importID: "i1", user: await auth.owner)
        }
        await pipeline.start()
        do { try await body(pipeline, source) } catch { await source.stop(); throw error }
        await source.stop()
        try await Task.sleep(for: .milliseconds(200))
    }

    static func until(_ seconds: TimeInterval, _ done: () async -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline, !(await done()) { try await Task.sleep(for: .milliseconds(100)) }
    }

    @Test func songsThatOnlyWaitDontHoldUpTheRest() async throws {
        let places = Pipeline.parallel
        let waiting = (1 ... places).map { ["wait\($0)"] }, moving = (1 ... places + 2).map { ["move\($0)"] }
        try await Self.run(waiting + moving, pacing: .init(settling: 1)) { _, source in
            try await Self.until(15) { await source.asked.count >= places * 2 }
            try await Task.sleep(for: .seconds(4))
            // Every place went to a song that moves, and there are no more than that.
            #expect(await source.asked.sorted() == (waiting + moving.prefix(places)).map { $0[0] }.sorted())
        }
    }

    @Test func onlySoManyWaitOnTheSide() async throws {
        try await Self.run((1 ... 30).map { ["wait\($0)"] }, pacing: .init(settling: 0)) { _, source in
            try await Self.until(20) { await source.asked.count >= Pipeline.aside }
            try await Task.sleep(for: .seconds(4))
            #expect(await source.asked.count <= Pipeline.aside + Pipeline.parallel)
        }
    }

    @Test func aCopyThatDoesntStartGivesWayAndTheLastOneWaits() async throws {
        try await Self.run([["wait1", "wait2"]], pacing: .init(settling: 1, patience: 2)) { pipeline, source in
            try await Self.until(15) { await source.asked.count == 2 }
            try await Task.sleep(for: .seconds(5))
            #expect(await source.asked == ["wait1", "wait2"])
            #expect(await source.letGo == ["wait1"])
            let job = await pipeline.jobs(for: nil).first
            #expect(job?.state == .downloading && job?.attempt == 2)
        }
    }

    @Test func aCopyThatCrawlsGivesWayAndTheLastOneGoesOnWithoutAPlace() async throws {
        let crawling = (1 ... Pipeline.parallel).map { ["crawl\($0)", "crawl\($0)b"] }
        try await Self.run(crawling + [["move1"]], pacing: .init(window: 2)) { _, source in
            try await Self.until(20) { await source.asked.contains("move1") }
            #expect(await source.asked.contains("move1"))
            try await Self.until(10) { await source.letGo.count == crawling.count }
            #expect(await Set(source.letGo) == Set(crawling.map { $0[0] }))
        }
    }

    @Test func copiesThatComeInAreChecked() async throws {
        try await Self.run((1 ... 8).map { ["done\($0)"] }, pacing: .init()) { pipeline, _ in
            // Eight checks at once, beside every other test: a small machine has needed 17 seconds.
            try await Self.until(60) { await pipeline.jobs(for: nil).allSatisfy { $0.state == .rejected } }
            let jobs = await pipeline.jobs(for: nil)
            #expect(jobs.count == 8 && jobs.allSatisfy { $0.state == .rejected }, "\(jobs.map { ($0.state, $0.reason, $0.checks?.count) })")
        }
    }

    /// Every step of every download used to write the whole list, which kept a server with a thousand requests from answering.
    @Test func progressIsWrittenDownNowAndThen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "pacing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        let auth = try Auth(config: config), source = Sharers(), file = config.data.appending(path: "jobs.json")
        let pipeline = Pipeline(config: config, auth: auth, sources: [source])
        let written = { try JSONDecoder().decode([Pipeline.Record].self, from: Data(contentsOf: file)).first?.job }
        _ = await pipeline.add(try Self.offer("move1"), alternates: [], playlist: nil, user: await auth.owner)
        // What somebody asked for is there at once.
        #expect(try written()?.state == .queued)
        await pipeline.start()
        // Counted from when it's under way: a busy machine can take seconds to begin.
        try await Self.until(30) { await (pipeline.jobs(for: nil).first?.progress ?? 0) > 0 }
        var writes = Set<Date>()
        let deadline = Date.now.addingTimeInterval(7)
        while Date.now < deadline {
            if let at = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date { writes.insert(at) }
            try await Task.sleep(for: .milliseconds(20))
        }
        // It reported some 70 times by now.
        #expect(writes.count <= 5)
        #expect(try written()?.state == .downloading)
        await pipeline.flush()
        #expect(try (written()?.progress ?? 0) > 0.07)
        await source.stop()
        try await Task.sleep(for: .milliseconds(200))
    }

    @Test func whatCountsAsCrawling() {
        let pacing = Pipeline.Pacing(), song: Int64 = 34_000_000
        #expect(pacing.crawls(from: 0.05, to: 0.15, of: song, in: 90)) // 38 KB/s
        #expect(pacing.crawls(from: 0.3, to: 0.3, of: song, in: 90)) // stopped
        #expect(!pacing.crawls(from: 0, to: 0.4, of: song, in: 90)) // 151 KB/s
        #expect(!pacing.crawls(from: 0.8, to: 0.95, of: song, in: 90)) // slow, but nearly in
    }
}
