import Foundation
@testable import MeMusicCore
import Testing

/// The mark of a file that isn't what its name says: written into it, and read back as a format that isn't lossless.
@Suite struct FLACTagTests {
    /// STREAMINFO, then what's asked for, then "sound".
    static func flac(comments: [String]? = nil, picture: Bool = false, id3: Bool = false, sound: Data) -> Data {
        func little(_ n: Int) -> Data { Data([UInt8(n & 0xff), UInt8(n >> 8 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 24 & 0xff)]) }
        var info = Data(repeating: 0, count: 34)
        info[0] = 0x10; info[2] = 0x10; info[10] = 0x0a; info[11] = 0xc4; info[12] = 0x42; info[13] = 0xf0; info[17] = 100 // 44.1 kHz, 16-bit, 100 samples
        var blocks: [(UInt8, Data)] = [(0, info)]
        if picture { blocks.append((6, Data(repeating: 7, count: 70_000))) }
        if let comments {
            var body = little(4) + Data("test".utf8) + little(comments.count)
            for c in comments { body += little(c.utf8.count) + Data(c.utf8) }
            blocks.append((4, body))
        }
        blocks.append((1, Data(repeating: 0, count: 500)))
        var out = (id3 ? Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, 5, 1, 2, 3, 4, 5]) : Data()) + Data("fLaC".utf8)
        for (n, (type, body)) in blocks.enumerated() {
            out += Data([type | (n == blocks.count - 1 ? 0x80 : 0), UInt8(body.count >> 16), UInt8(body.count >> 8 & 0xff), UInt8(body.count & 0xff)]) + body
        }
        return out + sound
    }

    @Test(arguments: [nil, ["TITLE=Song", "ARTIST=Band"], ["TITLE=Song", "lossy_source=MP3 128"]] as [[String]?], [false, true])
    func addsOneCommentAndLeavesTheRest(_ comments: [String]?, _ id3: Bool) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "tag-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }
        // More than is copied at a time.
        var sound = Data((0 ..< 251).map { UInt8($0) })
        while sound.count < 1_200_000 { sound += sound }
        try Self.flac(comments: comments, picture: true, id3: id3, sound: sound).write(to: url)

        #expect(FLACTag.set(AudioFormat.madeFromTag, to: "MP3 320", in: url))
        let info = try #require(FLACReader.read(url))
        #expect(info.comments[AudioFormat.madeFromTag] == "MP3 320")
        #expect(info.comments["TITLE"] == (comments == nil ? nil : "Song"))
        #expect(info.hasPicture && info.sampleRate == 44100 && info.bitDepth == 16 && info.totalSamples == 100)
        #expect(try Data(contentsOf: url).suffix(sound.count) == sound)
        // Again: replaced, not added to.
        #expect(FLACTag.set(AudioFormat.madeFromTag, to: "AAC", in: url))
        #expect(FLACReader.read(url)?.comments[AudioFormat.madeFromTag] == "AAC")
        #expect(try Data(contentsOf: url).suffix(sound.count) == sound)
    }

    @Test func leavesWhatIsntFLACAlone() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "tag-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }
        for data in [Data("RIFF nothing to see".utf8), Data("fLaC".utf8), Data("fLaC".utf8) + Data([0x84, 0, 0, 9]) + Data(repeating: 0xff, count: 9)] {
            try data.write(to: url)
            #expect(!FLACTag.set("A", to: "b", in: url))
            #expect(try Data(contentsOf: url) == data)
        }
    }

    @Test func aFakeSaysWhatItIs() throws {
        let fake = AudioFormat(codec: "FLAC", sampleRate: 44100, bitDepth: 16, madeFrom: "MP3 320")
        #expect(!fake.isLossless)
        #expect(fake.short == "MP3 quality" && fake.long == "MP3 quality · FLAC file" && fake.soundsLike == "MP3")
        let real = AudioFormat(codec: "FLAC", sampleRate: 44100, bitDepth: 16)
        #expect(real.isLossless && real.short == "FLAC 16/44.1" && real.soundsLike == "FLAC")
        // A format saved before there were marks.
        #expect(try JSONDecoder().decode(AudioFormat.self, from: Data(#"{"codec":"FLAC","sampleRate":44100,"bitDepth":16}"#.utf8)) == real)
    }

    @Test func aCheckKnowsWhatAFakeWasMadeFrom() {
        func from(_ khz: Double, _ codec: String? = nil) -> String? {
            var check = Job.TrackCheck(name: "a.flac", state: "done", verdict: .transcode(khz))
            check.blocks = codec.map { Job.Blocks(codec: $0, starts: []) }
            return check.madeFrom
        }
        #expect(from(20.25) == "MP3 320")
        #expect(from(19.5) == "MP3 256")
        #expect(from(Verifier.noCliff, "AAC") == "AAC")
        #expect(from(Verifier.noCliff) == "Lossy")
        #expect(Job.TrackCheck(name: "a.flac", state: "done", verdict: .lossless).madeFrom == nil)
    }
}

/// Levels every 500 Hz, as `Verifier.curve` gives them.
@Test func whereTheSoundOfALossyFileStops() {
    func levels(_ at: (Double) -> Float) -> [Float] { stride(from: 0.5, through: 21.5, by: 0.5).map(at) }
    // Measured: AAC 256 made from something that stopped at 16.2 kHz, and from something that stopped at 20.2.
    #expect(Verifier.end(of: levels { $0 <= 16 ? 0 : -61 - Float($0 - 16.5) * 6 }) == 16.25)
    #expect(Verifier.end(of: levels { $0 <= 20 ? 0 : -57 - Float($0 - 20.5) * 14 }) == 20.25)
    // An old recording that fades out, and noise all the way up.
    #expect(Verifier.end(of: levels { $0 < 12 ? 0 : -Float($0 - 12) * 6 }) == nil)
    #expect(Verifier.end(of: levels { _ in 0 }) == nil)
    #expect(Verifier.end(of: nil) == nil)
}
