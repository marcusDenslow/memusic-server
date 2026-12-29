import Foundation
@testable import MemusicServer
import MeMusicCore
import Testing
#if canImport(AVFoundation)
import AVFoundation
#endif

/// "Accept lower quality if nothing else is found": what's tried in which order, what's never let through, and that a fake
/// says it's one, in its own file.
@Suite struct LowerQualityTests {
    /// Hands over the file each offer names. "none": it can't be had.
    actor Copies: Source {
        nonisolated let id = "copies"
        nonisolated let name = "Copies"
        nonisolated let archivesDeliveries: Bool
        let results: [Offer]
        private(set) var asked: [String] = []
        init(_ results: [Offer] = [], owned: Bool = false) { self.results = results; archivesDeliveries = !owned }

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
            AsyncThrowingStream { $0.yield(SourceResults(offers: results, answered: 1)); $0.finish() }
        }
        func alternatives(to offer: Offer) async -> [Offer] { results.filter { $0.candidate.id != offer.candidate.id } }
        func cancel(_ offer: Offer) async {}
        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            asked.append(offer.candidate.id)
            let file = URL(filePath: try offer.decode(String.self))
            guard FileManager.default.fileExists(atPath: file.path) else { throw FetchFailure("That copy is gone") }
            try FileManager.default.copyItem(at: file, to: directory.appending(path: "01 - Song." + file.pathExtension))
        }
    }

    static func offer(_ id: String, _ file: URL?, kbps: Int? = nil) throws -> Offer {
        try Offer(candidate: Candidate(id: id, source: "copies", kind: .song, title: "Song", artist: "Band", files: 1, bytes: 1_000_000, seconds: 3,
                                       format: kbps == nil ? "FLAC" : "MP3", bitDepth: kbps == nil ? 16 : nil, sampleRate: 44100, bitrate: kbps,
                                       tier: kbps.map { $0 >= 300 ? 1 : $0 >= 190 ? 2 : 3 } ?? 0, flags: [],
                                       availability: .init(freeSlot: true, queue: 0, speed: 1_000_000)), payload: file?.path ?? "/none")
    }

    /// A server with these copies of one song, asked for the first of them, until it's done.
    func get(_ alternates: [Offer], lower: [Offer]?, owned: Bool = false) async throws -> (job: Job, asked: [String], comments: [String: String], left: [String]) {
        let root = FileManager.default.temporaryDirectory.appending(path: "lower-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path, "MEMUSIC_SPARE_GB": "0"])
        try config.prepare()
        let auth = try Auth(config: config), source = Copies(owned: owned)
        let pipeline = Pipeline(config: config, auth: auth, sources: [source])
        await pipeline.start()
        let made = await pipeline.add(alternates[0], alternates: Array(alternates.dropFirst()), playlist: nil, user: await auth.owner, lower: lower)
        var job = made
        let deadline = Date.now.addingTimeInterval(60)
        while Date.now < deadline, job.isActive {
            try await Task.sleep(for: .milliseconds(100))
            job = await pipeline.job(made.id, for: nil) ?? job
        }
        var comments: [String: String] = [:]
        if let file = await pipeline.inbox(for: nil).first?.files.first, let url = await pipeline.filePath(file.id, for: nil) {
            comments = FLACReader.read(url)?.comments ?? [:]
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: config.inbox.path).filter { $0.hasPrefix("j") }
        return (job, await source.asked, comments, left)
    }

    /// Files to choose from, made once: real, a good fake, a lesser one, a poor one, and lossy ones: AAC on a Mac, whose decoder
    /// goes by what's in a file; on Linux it's the name that says so.
    struct Files {
        let real, good, lesser, poor, mp3, poorMP3: URL
        static let shared = Result {
            let dir = FileManager.default.temporaryDirectory.appending(path: "lower-files-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            func make(_ name: String, _ khz: Double?) throws -> URL {
                let url = dir.appending(path: name)
                try TestFLAC.song(upTo: khz).write(to: url)
                return url
            }
            return try Files(real: make("real.flac", nil), good: make("good.flac", 20.2), lesser: make("lesser.flac", 19.2), poor: make("poor.flac", 16.2),
                             mp3: lossy(make("good.mp3", 20.2)), poorMP3: lossy(make("poor.mp3", 16.2)))
        }

        private static func lossy(_ file: URL) throws -> URL {
            #if canImport(AVFoundation)
            let flac = file.deletingPathExtension().appendingPathExtension("in.flac"), aac = file.deletingPathExtension().appendingPathExtension("m4a")
            try FileManager.default.moveItem(at: file, to: flac)
            let input = try AVAudioFile(forReading: flac)
            let output = try AVAudioFile(forWriting: aac, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
                                                                     AVEncoderBitRateKey: 256_000])
            let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length))!
            try input.read(into: buffer)
            try output.write(from: buffer)
            return aac
            #else
            return file
            #endif
        }
    }

    /// The decoder on Linux is ffmpeg: without it, nothing to test.
    static var canDecode: Bool {
        #if os(Linux)
        FFmpeg.available
        #else
        true
        #endif
    }

    @Test(.enabled(if: canDecode)) func switchedOffAFakeIsStillThrownOut() async throws {
        let f = try Files.shared.get()
        let got = try await get([Self.offer("fake", f.good)], lower: nil)
        #expect(got.job.state == .rejected && got.job.reason == "Fake · likely MP3 320" && got.job.lower == nil)
        #expect(got.left.isEmpty)
    }

    @Test(.enabled(if: canDecode)) func aLosslessCopyComesBeforeAnythingElse() async throws {
        let f = try Files.shared.get()
        let got = try await get([Self.offer("fake", f.good), Self.offer("real", f.real)], lower: [Self.offer("mp3", f.mp3, kbps: 320)])
        #expect(got.job.state == .ready && got.job.verdict == .lossless && got.job.lower == nil)
        #expect(got.asked == ["fake", "real"])
        #expect(got.comments[AudioFormat.madeFromTag] == nil)
        #expect(got.left == [got.job.id], "the fake that was kept in case goes")
    }

    @Test(.enabled(if: canDecode)) func aGoodMP3ComesBeforeAFake() async throws {
        let f = try Files.shared.get()
        let got = try await get([Self.offer("fake", f.good), Self.offer("gone", nil)], lower: [Self.offer("mp3", f.mp3, kbps: 320)])
        #expect(got.job.state == .ready && got.job.verdict == .lossy && got.job.lower == "MP3 320")
        #expect(got.asked == ["fake", "gone", "mp3"])
        #expect(got.left == [got.job.id])
    }

    @Test(.enabled(if: canDecode)) func theBestFakeIsSentAndSaysSo() async throws {
        let f = try Files.shared.get()
        // An "MP3 320" made out of a 128 isn't one.
        let got = try await get([Self.offer("lesser", f.lesser), Self.offer("good", f.good), Self.offer("poor", f.poor)],
                                lower: [Self.offer("mp3", f.poorMP3, kbps: 320)])
        #expect(got.asked == ["lesser", "good", "poor", "mp3"])
        #expect(got.job.state == .ready && got.job.verdict == .lossy && got.job.lower == "MP3 quality" && got.job.reason == nil)
        #expect(got.job.candidate.id == "good")
        #expect(got.comments[AudioFormat.madeFromTag] == "MP3 320")
        #expect(got.left == [got.job.id])
    }

    @Test(.enabled(if: canDecode)) func nothingPoorGetsThrough() async throws {
        let f = try Files.shared.get()
        let got = try await get([Self.offer("poor", f.poor)], lower: [Self.offer("mp3", f.poorMP3, kbps: 320)])
        #expect(got.job.state == .rejected && got.job.lower == nil)
        #expect(got.left.isEmpty)
    }

    /// Filed in the library here with its mark: asked for again, it's what it says it is.
    @Test(.enabled(if: canDecode)) func aMarkedFileFromTheLibraryIsntRejected() async throws {
        let f = try Files.shared.get()
        let marked = FileManager.default.temporaryDirectory.appending(path: "marked-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: marked) }
        try FileManager.default.copyItem(at: f.good, to: marked)
        #expect(FLACTag.set(AudioFormat.madeFromTag, to: "MP3 320", in: marked))
        let mine = try await get([Self.offer("mine", marked)], lower: nil, owned: true)
        #expect(mine.job.state == .ready && mine.job.verdict == .lossy && mine.job.lower == "MP3 quality")
        // From anywhere else the mark changes nothing.
        let theirs = try await get([Self.offer("theirs", marked)], lower: nil)
        #expect(theirs.job.state == .rejected)
    }

    @Test func aPlaylistSongTakesWhatWasAskedFor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "finder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path])
        try config.prepare()
        let auth = try Auth(config: config), song = ImportTrack(title: "Song", artist: "Band", album: nil, seconds: 3, isrc: nil)
        func find(_ offers: [Offer], lower: Bool?) async throws -> SongFinder.Found? {
            try await SongFinder(searches: Searches(sources: [Copies(offers)]), auth: auth).match(song, quality: .efficient, own: false, lower: lower)
        }
        let flac = try Self.offer("flac", nil), good = try Self.offer("320", nil, kbps: 320), poor = try Self.offer("128", nil, kbps: 128)
        #expect(try await find([good, poor], lower: false) == nil)
        let taken = try await find([good, poor], lower: true)
        #expect(taken?.offer.candidate.id == "320" && taken?.alternates.isEmpty == true)
        #expect(try await find([poor], lower: true) == nil)
        // Apps from before the switch: whatever there is, as it was.
        #expect(try await find([poor], lower: nil)?.offer.candidate.id == "128")
        for lower in [nil, false, true] { #expect(try await find([good, flac], lower: lower)?.offer.candidate.id == "flac") }
    }
}

/// FLAC files without an encoder: every sample written out as it is, in 16-bit mono at 44.1 kHz.
enum TestFLAC {
    /// Three seconds of noise. `khz`: with nothing above it, as an MP3 encoder leaves it.
    static func song(upTo khz: Double?) -> Data {
        let size = 4096, blocks = 33
        var x: UInt64 = 7
        func random() -> UInt64 { x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return x >> 33 }
        var samples: [Int16]
        if let khz {
            // One stretch as long as the check's FFT, made of every pitch up to there, over and over.
            let sine = (0 ..< size).map { sin(2 * .pi * Double($0) / Double(size)) }
            var wave = [Double](repeating: 0, count: size)
            for bin in 1 ... Int(khz * 1000 / 44100 * Double(size)) {
                let phase = Int(random() % UInt64(size))
                for n in 0 ..< size { wave[n] += sine[(bin * n + phase) & (size - 1)] }
            }
            let peak = wave.map(abs).max() ?? 1
            let one = wave.map { Int16($0 / peak * 20000) }
            samples = (0 ..< blocks).flatMap { _ in one }
        } else {
            samples = (0 ..< size * blocks).map { _ in Int16(truncatingIfNeeded: Int(random() & 0xffff) - 32768) / 3 }
        }

        var out = Data("fLaC".utf8)
        let total = samples.count
        out += [0x80, 0, 0, 34, UInt8(size >> 8), UInt8(size & 0xff), UInt8(size >> 8), UInt8(size & 0xff), 0, 0, 0, 0, 0, 0]
        out += [0x0a, 0xc4, 0x40, 0xf0, UInt8(total >> 24 & 0xff), UInt8(total >> 16 & 0xff), UInt8(total >> 8 & 0xff), UInt8(total & 0xff)]
        out += [UInt8](repeating: 0, count: 16)
        for block in 0 ..< blocks {
            var frame: [UInt8] = [0xff, 0xf8, 0xc9, 0x08, UInt8(block)] // 4096 samples, 44.1 kHz, mono, 16-bit
            frame.append(crc8(frame))
            frame.append(0x02) // as it is
            for s in samples[block * size ..< (block + 1) * size] { frame += [UInt8(truncatingIfNeeded: s >> 8), UInt8(truncatingIfNeeded: s)] }
            let sum = crc16(frame)
            out += frame + [UInt8(sum >> 8), UInt8(sum & 0xff)]
        }
        return out
    }

    private static func crc8(_ bytes: [UInt8]) -> UInt8 {
        bytes.reduce(0) { sum, byte in (0 ..< 8).reduce(sum ^ byte) { c, _ in c & 0x80 != 0 ? c << 1 ^ 0x07 : c << 1 } }
    }

    private static func crc16(_ bytes: [UInt8]) -> UInt16 {
        bytes.reduce(0) { sum, byte in (0 ..< 8).reduce(sum ^ UInt16(byte) << 8) { c, _ in c & 0x8000 != 0 ? c << 1 ^ 0x8005 : c << 1 } }
    }
}
