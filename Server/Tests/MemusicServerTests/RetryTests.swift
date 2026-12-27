import Foundation
@testable import MemusicServer
import MeMusicCore
import Testing

/// A copy that fails while its source takes its time to let go of it: the next copy gets its turn, and the failed one isn't
/// asked for again meanwhile. It once was, and the request then held one of the two places for fetching for good, without
/// fetching: two of those, and nothing on the server moved until it was restarted.
@Suite struct RetryTests {
    /// Its copy "bad" fails at once, and letting go of that takes longer than the pipeline waits between looks at its queue.
    actor SlowToLetGo: Source {
        nonisolated let id = "slow"
        nonisolated let name = "Slow"
        nonisolated let archivesDeliveries = true
        private(set) var asked: [String] = []

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> { AsyncThrowingStream { $0.finish() } }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async { try? await Task.sleep(for: .seconds(4)) }

        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            asked.append(offer.candidate.id)
            if asked == ["bad"] { throw FetchFailure("The sharer stopped answering") }
            try await Task.sleep(for: .seconds(60))
        }
    }

    static func offer(_ id: String) throws -> Offer {
        try Offer(candidate: Candidate(id: id, source: "slow", kind: .album, title: "Noise", artist: "Tester", files: 1, bytes: 1_000_000,
                                       seconds: 4, format: "FLAC", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [],
                                       availability: Candidate.Availability(freeSlot: true, queue: 0, speed: 1_000_000)), payload: "x")
    }

    @Test func aFailedCopyGivesItsPlaceToTheNext() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        let auth = try Auth(config: config), source = SlowToLetGo()
        let pipeline = Pipeline(config: config, auth: auth, sources: [source])
        await pipeline.start()
        let job = await pipeline.add(try Self.offer("bad"), alternates: [try Self.offer("good")], playlist: nil, user: await auth.owner)

        let deadline = Date.now.addingTimeInterval(15)
        while Date.now < deadline, !(await source.asked.contains("good")) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(await source.asked == ["bad", "good"])
        let now = await pipeline.job(job.id, for: nil)
        #expect(now?.state == .downloading)
        #expect(now?.attempt == 2)
    }
}
