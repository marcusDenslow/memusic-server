import Foundation
import Hummingbird
@testable import MemusicServer
import MeMusicCore
import Testing

/// The song check inside the real pipeline: a stand-in `fpcalc` on PATH and a stand-in AcoustID on a free port. A
/// song that sounds like someone else's is thrown out like a fake; one that's what it says passes, with what was heard
/// on its check for the phone.
@Suite(.serialized) struct SongCheckPipelineTests {
    /// Hands over its one file at once.
    actor OneFile: Source {
        nonisolated let id = "one"
        nonisolated let name = "One"
        /// false: a library that's already on the server.
        nonisolated let archivesDeliveries: Bool
        let file: URL
        init(_ file: URL, owned: Bool) { self.file = file; archivesDeliveries = !owned }
        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> { AsyncThrowingStream { $0.finish() } }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async {}
        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            try FileManager.default.copyItem(at: file, to: directory.appending(path: file.lastPathComponent))
        }
    }

    /// A shell script answering like `fpcalc -json`, first on PATH.
    static func fakeFpcalc(in dir: URL) throws {
        let script = dir.appending(path: "fpcalc")
        try "#!/bin/sh\necho '{\"duration\": 4.0, \"fingerprint\": \"AQADtEST\"}'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        if !path.hasPrefix(dir.path) { setenv("PATH", dir.path + ":" + path, 1) }
    }

    /// AcoustID's lookup, always hearing the same recording. Returns its address and the task serving it.
    static func fakeAcoustID(title: String, artist: String) async throws -> URL {
        let router = Router()
        router.post("v2/lookup") { request, _ -> Response in
            let key = request.headers.first { $0.name.canonicalName == "acoustid-app-key" }?.value
            let body = key == "test-app"
                ? #"{"status": "ok", "results": [{"score": 0.96, "id": "a1", "recordings": [{"title": "\#(title)", "artists": [{"name": "\#(artist)"}]}]}]}"#
                : #"{"status": "error", "error": {"code": 4, "message": "invalid API key"}}"#
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(string: body)))
        }
        let port = AsyncStream<Int>.makeStream()
        let app = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)),
                              onServerRunning: { port.continuation.yield($0.localAddress?.port ?? 0) })
        Task { try await app.runService() } // never stopped: see PluginTests.withPlugin
        var bound = 0
        for await p in port.stream { bound = p; break }
        return URL(string: "http://127.0.0.1:\(bound)/v2/lookup")!
    }

    func run(hearing title: String, by artist: String, owned: Bool = false, acceptedFake: Bool = false) async throws -> Job {
        let root = FileManager.default.temporaryDirectory.appending(path: "songcheck-\(UUID().uuidString)")
        let bin = root.appending(path: "bin"), peer = root.appending(path: "peer")
        for dir in [bin, peer] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Self.fakeFpcalc(in: bin)
        let url = try await Self.fakeAcoustID(title: title, artist: artist)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = peer.appending(path: "01 - Paranoid Android." + (acceptedFake ? "flac" : "wav"))
        if acceptedFake { try TestFLAC.song(upTo: 20.2).write(to: file) } else { try PlayNowTests.noise(file, seed: 7) }
        let config = ServerConfig.fromEnvironment([
            "MEMUSIC_DATA": root.appending(path: "data").path, "MEMUSIC_SPARE_GB": "0",
            "MEMUSIC_ACOUSTID_APP": "test-app", "MEMUSIC_ACOUSTID_KEY": "test-user", "MEMUSIC_ACOUSTID_URL": url.absoluteString,
        ])
        #expect(SongCheck.unavailable(config) == nil)
        try config.prepare()
        let auth = try Auth(config: config)
        let pipeline = Pipeline(config: config, auth: auth, sources: [OneFile(file, owned: owned)])
        await pipeline.start()
        let candidate = Candidate(id: "c1", source: "one", kind: .song, title: "Paranoid Android", artist: "Radiohead", files: 1,
                                  bytes: 700_000, seconds: 4, format: "WAV", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0,
                                  flags: [], availability: .init(freeSlot: true, queue: 0, speed: 1_000_000))
        let job = await pipeline.add(try Offer(candidate: candidate, payload: "x"), alternates: [], playlist: nil, user: await auth.owner,
                                     lower: acceptedFake ? [] : nil)
        var last = job
        let deadline = Date.now.addingTimeInterval(40)
        while Date.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
            guard let now = await pipeline.job(job.id, for: nil) else { continue }
            last = now
            if !now.isActive { break }
        }
        return last
    }

    @Test func someoneElsesSongIsThrownOut() async throws {
        guard FFmpeg.available else { return }
        let job = try await run(hearing: "Wonderwall", by: "Oasis")
        #expect(job.state == .rejected)
        #expect(job.reason?.contains("Wonderwall by Oasis") == true)
        #expect((job.rejectedChecks ?? job.checks)?.first?.heard?.state == Job.Heard.different)
    }

    /// Lower quality is accepted, another song isn't: a fake is listened to before it's kept.
    @Test(arguments: [("Wonderwall", "Oasis", Job.State.rejected, Job.Heard.different), ("Paranoid Android", "Radiohead", .ready, Job.Heard.same)])
    func aFakeHasToBeTheRightSong(_ title: String, _ artist: String, _ state: Job.State, _ heard: String) async throws {
        guard FFmpeg.available else { return }
        let job = try await run(hearing: title, by: artist, acceptedFake: true)
        #expect(job.state == state)
        #expect((job.rejectedChecks ?? job.checks)?.first?.heard?.state == heard)
        #expect(job.lower == (state == .ready ? "MP3 quality" : nil))
    }

    /// The owner's own file is what they put there, whatever AcoustID makes of it.
    @Test func theOwnersOwnIsOnlyNoted() async throws {
        guard FFmpeg.available else { return }
        let job = try await run(hearing: "Wonderwall", by: "Oasis", owned: true)
        #expect(job.state == .ready)
        #expect(job.checks?.first?.heard?.state == Job.Heard.different)
    }

    @Test func theSongItSaysPasses() async throws {
        guard FFmpeg.available else { return }
        let job = try await run(hearing: "Paranoid Android", by: "Radiohead")
        #expect(job.state == .ready)
        #expect(job.checks?.first?.heard?.state == Job.Heard.same)
        #expect(job.steps?.contains { $0.text.contains("1 of 1 song heard to be what it says") } == true)
    }
}
