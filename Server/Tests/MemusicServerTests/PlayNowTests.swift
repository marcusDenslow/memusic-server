import Foundation
@testable import MemusicServer
import MeMusicCore
import Testing

/// A play-now request (▶ in search) through the real pipeline, with a source that hands over its files one at a time:
/// each track is offered the moment it lands and passes its check, the request never reaches the inbox, and at the end
/// it's filed in the library with the shelf still serving every track it offered.
@Suite(.serialized) struct PlayNowTests {
    /// A source that copies its files into the request's folder one by one, a moment apart, saying so as each lands. The last
    /// one waits until something has been offered: how long a check takes is up to the machine.
    actor SlowSource: Source {
        nonisolated let id = "slow"
        nonisolated let name = "Slow"
        nonisolated let archivesDeliveries = true
        let files: [URL]
        let gap: Duration
        private var offered = false

        init(files: [URL], gap: Duration = .milliseconds(300)) {
            self.files = files
            self.gap = gap
        }

        func handOverTheLast() { offered = true }

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> { AsyncThrowingStream { $0.finish() } }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async {}

        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            // With its own cover: without one, MusicBrainz is asked over the internet, which can take longer than the test waits.
            try Data(repeating: 1, count: 2000).write(to: directory.appending(path: "cover.jpg"))
            for (n, file) in files.enumerated() {
                try await Task.sleep(for: gap)
                let patience = Date.now.addingTimeInterval(30)
                while n == files.count - 1, !offered, Date.now < patience { try await Task.sleep(for: .milliseconds(50)) }
                await report(.progress(fraction: Double(n) / Double(files.count), speed: 1_000_000, eta: nil, place: nil))
                try FileManager.default.copyItem(at: file, to: directory.appending(path: file.lastPathComponent))
                await report(.landed(file.lastPathComponent))
            }
        }
    }

    /// A few seconds of 16-bit stereo noise as a WAV: real lossless audio as far as the check can tell.
    static func noise(_ url: URL, seconds: Int = 4, seed: UInt64) throws {
        let rate = 44100, frames = rate * seconds, bytes = frames * 4
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + bytes)); data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(2); u32(UInt32(rate)); u32(UInt32(rate * 4)); u16(4); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(UInt32(bytes))
        var x = seed
        for _ in 0 ..< frames * 2 {
            x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let sample = Int16(truncatingIfNeeded: Int(x >> 48) - 32768) / 3
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        try data.write(to: url)
    }

    @Test func eachTrackIsOfferedAsItLandsThenFiled() async throws {
        // The check needs a decoder and the track's facts need ffprobe: on a machine without ffmpeg, nothing to test.
        guard FFmpeg.available else { return }
        let root = FileManager.default.temporaryDirectory.appending(path: "playnow-\(UUID().uuidString)")
        let peer = root.appending(path: "peer")
        try FileManager.default.createDirectory(at: peer, withIntermediateDirectories: true)
        let files = try (1 ... 3).map { n -> URL in
            let url = peer.appending(path: "0\(n) - Track \(n).wav")
            try Self.noise(url, seed: UInt64(n))
            return url
        }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.appending(path: "data").path, "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        let auth = try Auth(config: config)
        let source = SlowSource(files: files)
        let pipeline = Pipeline(config: config, auth: auth, sources: [source])
        await pipeline.start()

        let candidate = Candidate(id: "c1", source: "slow", kind: .album, title: "Noise", artist: "Tester", files: 3, bytes: 3_000_000,
                                  seconds: 12, format: "WAV", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [],
                                  availability: Candidate.Availability(freeSlot: true, queue: 0, speed: 1_000_000))
        let job = await pipeline.add(try Offer(candidate: candidate, payload: "x"), alternates: [], playlist: nil,
                                     user: await auth.owner, stream: true, keep: true)
        #expect(job.stream == true)

        var offeredWhileFetching = false
        var last = job
        let deadline = Date.now.addingTimeInterval(75)
        while Date.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
            guard let now = await pipeline.job(job.id, for: nil) else { continue }
            last = now
            if now.state == .downloading, (now.playable?.tracks.count ?? 0) >= 1 {
                offeredWhileFetching = true
                await source.handOverTheLast()
            }
            if !now.isActive { break }
        }

        #expect(offeredWhileFetching, "the first track should be playable before the last one has landed")
        #expect(last.state == .delivered)
        let tracks = last.playable?.tracks ?? []
        #expect(tracks.count == 3)
        #expect(tracks.map(\.file) == files.map(\.lastPathComponent))
        // Never in the inbox: the phone's delivery would take it into the library.
        #expect(await pipeline.inbox(for: nil).isEmpty)
        // Filed in the library, and the shelf followed the files there.
        let filed = config.library.appending(path: "Tester - Noise")
        for track in tracks {
            let url = await pipeline.shelf.file(track.id, for: nil)
            #expect(url?.deletingLastPathComponent().standardizedFileURL.path == filed.standardizedFileURL.path)
        }
        try? FileManager.default.removeItem(at: root)
    }
}
