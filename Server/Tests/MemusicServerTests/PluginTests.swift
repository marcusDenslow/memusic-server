import Foundation
@testable import MemusicPluginKit
@testable import MemusicServer
import MeMusicCore
import Testing

/// A source served by `PluginHost` and reached through `RemoteSource`, over real HTTP on a free port: what the
/// server sees must be what the plugin's source said, and a failure, a cancel and a wrong key must come through.
@Suite(.serialized) struct PluginTests {
    /// Answers every search with two albums in two steps, fetches by writing two files, and fails on request.
    actor FakeSource: Source {
        nonisolated let id = "fake"
        nonisolated let name = "Fake"
        nonisolated let archivesDeliveries = false
        var cancelled: [String] = []
        var lastRequester: Requester?

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true, detail: "all good") }

        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
            AsyncThrowingStream { continuation in
                let task = Task {
                    await self.saw(Requester.current)
                    let first = try Self.offer("a1", query + " one")
                    continuation.yield(SourceResults(offers: [first], answered: 1))
                    try await Task.sleep(for: .milliseconds(300))
                    continuation.yield(SourceResults(offers: [first, try Self.offer("a2", query + " two")], answered: 2))
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        private func saw(_ requester: Requester?) { lastRequester = requester }

        static func offer(_ id: String, _ title: String) throws -> Offer {
            let candidate = Candidate(id: id, source: "fake", kind: .album, title: title, artist: "Tester", files: 2, bytes: 100,
                                      seconds: 60, format: "FLAC", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [],
                                      availability: .init(freeSlot: true, queue: 0, speed: 0))
            return try Offer(candidate: candidate, payload: ["where": "shelf-\(id)"])
        }

        func alternatives(to offer: Offer) async -> [Offer] {
            [(try? Self.offer("alt", offer.candidate.title + " (another)"))].compactMap { $0 }
        }

        func lower(than offer: Offer) async -> [Offer] {
            [(try? Self.offer("mp3", offer.candidate.title + " (MP3)"))].compactMap { $0 }
        }

        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            let payload = try offer.decode([String: String].self)
            lastRequester = Requester.current
            await report(.note(stage: "ask", text: "Fetching from \(payload["where"] ?? "?")"))
            if offer.candidate.title.contains("broken") { throw FetchFailure("That copy is gone") }
            if offer.candidate.title.contains("slow") { try await Task.sleep(for: .seconds(30)) }
            for n in 1 ... 2 {
                try Data("track \(n)".utf8).write(to: directory.appending(path: "0\(n).flac"))
                await report(.progress(fraction: Double(n) / 2, speed: 1000, eta: nil, place: nil))
                await report(.landed("0\(n).flac"))
            }
        }

        func cancel(_ offer: Offer) async { cancelled.append(offer.candidate.id) }
    }

    actor Events {
        var all: [FetchEvent] = []
        func add(_ e: FetchEvent) { all.append(e) }
    }

    /// Runs the host on a free port for the length of `body`.
    static func withPlugin(_ source: FakeSource, key: String? = nil, clientKey: String? = nil,
                           _ body: (RemoteSource) async throws -> Void) async throws {
        let port = AsyncStream<Int>.makeStream()
        // Never stopped, it goes when the tests are done: stopping a server just as a connection comes in can bring the
        // whole process down (https://github.com/hummingbird-project/hummingbird/issues/939).
        Task { try await PluginHost.run(source, port: 0, key: key) { port.continuation.yield($0) } }
        var bound = 0
        for await p in port.stream { bound = p; break }
        try await body(RemoteSource(id: "fake", url: URL(string: "http://127.0.0.1:\(bound)")!, key: clientKey ?? key))
    }

    @Test func describesAndReportsStatus() async throws {
        try await Self.withPlugin(FakeSource()) { remote in
            let status = await remote.status()
            #expect(status.ready && status.detail == "all good" && status.id == "fake")
            #expect(remote.name == "Fake" && remote.archivesDeliveries == false)
        }
    }

    @Test func searchStreamsEachListAndCarriesTheRequester() async throws {
        let source = FakeSource()
        try await Self.withPlugin(source) { remote in
            let who = Requester(user: "ola", priority: 3, background: false)
            let stream = Requester.$current.withValue(who) { remote.search("noise") }
            var lists: [[String]] = []
            for try await results in stream { lists.append(results.offers.map(\.candidate.title)) }
            #expect(lists.last == ["noise one", "noise two"])
            #expect(await source.lastRequester?.user == "ola")
            // The payload went through untouched.
            let alternatives = await remote.alternatives(to: try FakeSource.offer("a1", "noise one"))
            #expect(alternatives.first?.candidate.title == "noise one (another)")
            #expect(try alternatives.first?.decode([String: String].self)["where"] == "shelf-alt")
            #expect(await remote.lower(than: try FakeSource.offer("a1", "noise one")).map(\.candidate.title) == ["noise one (MP3)"])
        }
    }

    @Test func fetchWritesFilesAndTellsTheStory() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plugin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = FakeSource()
        try await Self.withPlugin(source) { remote in
            let events = Events()
            try await Requester.$current.withValue(Requester(user: "ola", priority: 0, background: true)) {
                try await remote.fetch(try FakeSource.offer("a1", "ok"), into: dir) { await events.add($0) }
            }
            // It knows an import's songs from what somebody asked for themselves.
            #expect(await source.lastRequester?.background == true)
            let landed = await events.all.compactMap { if case let .landed(name) = $0 { name } else { nil } }
            #expect(landed == ["01.flac", "02.flac"])
            let notes = await events.all.compactMap { if case let .note(_, text) = $0 { text } else { nil } }
            #expect(notes == ["Fetching from shelf-a1"])
            #expect(FileManager.default.fileExists(atPath: dir.appending(path: "02.flac").path))
        }
    }

    @Test func aFailureArrivesWithItsReason() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plugin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Self.withPlugin(FakeSource()) { remote in
            await #expect(throws: FetchFailure.self) {
                try await remote.fetch(try FakeSource.offer("b", "broken"), into: dir) { _ in }
            }
            do {
                try await remote.fetch(try FakeSource.offer("b", "broken"), into: dir) { _ in }
            } catch let failure as FetchFailure {
                #expect(failure.reason == "That copy is gone")
            }
        }
    }

    @Test func cancellingStopsTheFetchAndCancelReachesTheSource() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plugin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = FakeSource()
        try await Self.withPlugin(source) { remote in
            let offer = try FakeSource.offer("s", "slow")
            let fetch = Task { try await remote.fetch(offer, into: dir) { _ in } }
            try await Task.sleep(for: .milliseconds(500))
            fetch.cancel()
            await #expect(throws: CancellationError.self) { try await fetch.value }
            await remote.cancel(offer)
            #expect(await source.cancelled == ["s"])
        }
    }

    /// On Linux about one finished search in forty used to bring the whole server down (`URLSession.answer(to:)`).
    @Test func manySearchesLeaveTheServerStanding() async throws {
        try await Self.withPlugin(FakeSource()) { remote in
            for round in 0 ..< 8 {
                try await withThrowingTaskGroup(of: Int.self) { group in
                    for i in 0 ..< 5 {
                        group.addTask {
                            var last = 0
                            for try await results in remote.search("noise \(round) \(i)") { last = results.offers.count }
                            return last
                        }
                    }
                    for try await found in group { #expect(found == 2) }
                }
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(await remote.status().ready)
        }
    }

    @Test func aWrongKeyIsRefused() async throws {
        try await Self.withPlugin(FakeSource(), key: "right", clientKey: "wrong") { remote in
            #expect(await remote.status().ready == false)
        }
        try await Self.withPlugin(FakeSource(), key: "right") { remote in
            #expect(await remote.status().ready == true)
        }
    }

    @Test func pluginsComeFromEitherSetting() {
        let found = ServerConfig.plugins([
            "MEMUSIC_PLUGINS": "bandcamp=http://bc:8485, broken, lidarr=http://lidarr:8485",
            "MEMUSIC_PLUGIN_FAKE": "http://fake:8485",
            "MEMUSIC_PLUGIN_EMPTY": "",
            "MEMUSIC_PLUGIN_KEY": "secret",
        ])
        #expect(found.map(\.id) == ["bandcamp", "fake", "lidarr"])
        #expect(found.first?.url.absoluteString == "http://bc:8485")
    }
}
