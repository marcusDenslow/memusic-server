import Foundation
@testable import MeMusicCore
import Testing

// MARK: Names

@Test(arguments: [
    ("No_Doubt-Tragic_Kingdom-CD-FLAC-1995-PERFECT", "No Doubt", "Tragic Kingdom", "1995"),
    ("Wet_Leg-Moisturizer-24BIT-96KHZ-WEB-FLAC-2025-X", "Wet Leg", "Moisturizer", "2025"),
    ("Cocteau Twins - Heaven or Las Vegas (1990) [FLAC 16-44]", "Cocteau Twins", "Heaven or Las Vegas", "1990"),
    ("Tragic Kingdom FLAC 24bit", nil, "Tragic Kingdom", nil),
    ("1991 - Nevermind", nil, "Nevermind", "1991"),
])
func folderNames(raw: String, artist: String?, album: String, year: String?) {
    #expect(Names.folder(raw) == Names.Folder(artist: artist, album: album, year: year))
}

@Test func songNames() {
    #expect(Names.song("10-no_doubt-dont_speak.flac", folderArtist: nil) == ("No Doubt", "Dont Speak"))
    #expect(Names.song("03 - Cherry-coloured Funk.flac", folderArtist: "Cocteau Twins") == ("Cocteau Twins", "Cherry-coloured Funk"))
    #expect(Names.song("Cocteau Twins - Iceblink Luck.flac", folderArtist: nil) == ("Cocteau Twins", "Iceblink Luck"))
}

@Test(arguments: [
    ("Mira Vale", nil, "Mira Vale"),
    ("Mira Vale feat. Halden", nil, "Mira Vale"),
    ("Mira Vale (ft. Halden & Juno Park)", nil, "Mira Vale"),
    ("Mira Vale Featuring Halden", nil, "Mira Vale"),
    // Not cut on a guess: these are names.
    ("Simon & Garfunkel", nil, "Simon & Garfunkel"),
    ("Tyler, The Creator", nil, "Tyler, The Creator"),
    ("Little Feat", nil, "Little Feat"),
    ("Defeater", nil, "Defeater"),
    ("Daft Punk", nil, "Daft Punk"),
    ("Daft Punk FT. Halden", nil, "Daft Punk"),
    ("Mira Vale[feat Halden]", nil, "Mira Vale"),
    ("Mira Vale/ft Halden", nil, "Mira Vale/"),
    (" Mira Vale ", nil, "Mira Vale"),
    // The album says who it is.
    ("Mira Vale, Halden", "Mira Vale", "Mira Vale"),
    ("Mira Vale & Halden", "Mira Vale", "Mira Vale"),
    ("Mira Vale x Halden", "Mira Vale", "Mira Vale"),
    ("Mira Valentine", "Mira Vale", "Mira Valentine"),
    ("Tyler, The Creator", "Tyler, The Creator", "Tyler, The Creator"),
    ("Halden", "Various Artists", "Halden"),
])
func leadArtist(artist: String, album: String?, lead: String) {
    #expect(Names.lead(artist, albumArtist: album) == lead)
}

@Test func yearInADate() {
    #expect(TrackMeta.year("1997") == 1997)
    #expect(TrackMeta.year("1997-06-16") == 1997)
    #expect(TrackMeta.year("19970616") == 1997)
    #expect(TrackMeta.year("16/06/1997") == 1997)
    #expect(TrackMeta.year("0000") == nil)
    #expect(TrackMeta.year("") == nil)
    #expect(TrackMeta.year(nil) == nil)
}

// MARK: M3U

private func track(_ id: String, _ title: String?, _ artist: String?, _ seconds: Double) -> Track {
    Track(id: id, url: URL(fileURLWithPath: "/Documents/" + id),
          meta: TrackMeta(title: title, artist: artist, duration: seconds, format: AudioFormat(codec: "FLAC", sampleRate: 44100), hasArt: false))
}

@Test func m3uText() {
    let text = M3U.text(for: [track("Music/Album/01 - One.flac", "One", "Band", 201.4), track("Music/Songs/03 - two.flac", nil, nil, 99.5)],
                        description: "For the\ncar", from: "Playlists/Road Trip.m3u8")
    #expect(text == """
    #EXTM3U
    #MEMUSIC-DESCRIPTION:For the car
    #EXTINF:201,Band - One
    ../Music/Album/01 - One.flac
    #EXTINF:100,two
    ../Music/Songs/03 - two.flac

    """)
}

@Test func m3uAdding() {
    let one = track("Music/A/01.flac", "One", "Band", 60), two = track("Music/A/02.flac", "Two", "Band", 60)
    let existing = "#EXTM3U\n#MEMUSIC-DESCRIPTION:Mine\n#EXTINF:60,Band - One\n../Music/A/01.flac\n"
    // Liked: newest first, under the header; a song already there isn't added twice.
    #expect(M3U.adding([one, two], to: existing, atTop: true)
        == "#EXTM3U\n#MEMUSIC-DESCRIPTION:Mine\n#EXTINF:60,Band - Two\n../Music/A/02.flac\n#EXTINF:60,Band - One\n../Music/A/01.flac\n")
    #expect(M3U.adding([two], to: existing, atTop: false) == existing + "#EXTINF:60,Band - Two\n../Music/A/02.flac\n")
    // No file yet, or one from a player that skipped the header.
    #expect(M3U.adding([one], to: nil, atTop: false) == "#EXTM3U\n#EXTINF:60,Band - One\n../Music/A/01.flac\n")
    #expect(M3U.adding([], to: "../Music/A/01.flac", atTop: false) == "#EXTM3U\n../Music/A/01.flac\n")
}

@Test func m3uWriteRoundTrip() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "m3u-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Playlists/Liked.m3u8")
    M3U.write([track("Music/A/01.flac", "One", nil, 60)], description: nil, to: file, root: root)
    #expect(M3U.relativePath(of: file, in: root) == "Playlists/Liked.m3u8")
    #expect(try String(contentsOf: file, encoding: .utf8) == "#EXTM3U\n#EXTINF:60,One\n../Music/A/01.flac\n")
}

// MARK: Models

/// The Helper saves verdicts in inbox-v2.json with Swift's synthesized enum coding; the move must keep that shape.
@Test func verdictKeepsSavedShape() throws {
    let saved = #"[{"transcode":{"_0":20.25}},{"lossless":{}},{"unchecked":{"_0":"busy"}},{"unplayable":{}}]"#
    let verdicts = try JSONDecoder().decode([Verdict].self, from: Data(saved.utf8))
    #expect(verdicts == [.transcode(20.25), .lossless, .unchecked("busy"), .unplayable])
    let again = try JSONDecoder().decode([Verdict].self, from: JSONEncoder().encode(verdicts))
    #expect(again == verdicts)
}

@Test func candidateFromDocSample() throws {
    let json = """
    { "id": "c_8f2", "source": "folder", "kind": "album", "title": "Heaven or Las Vegas", "artist": "Cocteau Twins",
      "files": 10, "bytes": 297000000, "seconds": 2240, "format": "FLAC", "bitDepth": 16, "sampleRate": 44100,
      "bitrate": null, "tier": 0, "flags": ["coverIncluded", "somethingNewer"],
      "availability": { "freeSlot": true, "queue": 0, "speed": 4200000 } }
    """
    let c = try JSONDecoder().decode(Candidate.self, from: Data(json.utf8))
    #expect(c.kind == .album && c.tier == 0 && c.bitrate == nil && c.availability.speed == 4_200_000)
    #expect(c.flags == [.coverIncluded, Candidate.Flag(rawValue: "somethingNewer")]) // unknown flags still decode
    let job = Job(id: "j1", candidate: c, playlist: "Liked")
    #expect(try JSONDecoder().decode(Job.self, from: JSONEncoder().encode(job)) == job)
}

// MARK: FLACReader

/// A minimal FLAC header: STREAMINFO (24-bit, 96 kHz, 10 s) and a Vorbis comment block.
@Test func flacHeader() throws {
    func u24(_ n: Int) -> [UInt8] { [UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] }
    func le32(_ n: Int) -> [UInt8] { (0 ..< 4).map { UInt8(n >> ($0 * 8) & 0xff) } }
    let rate = 96000, bits = 24, total = 960_000
    var info = [UInt8](repeating: 0, count: 34)
    info[10] = UInt8(rate >> 12 & 0xff); info[11] = UInt8(rate >> 4 & 0xff)
    info[12] = UInt8((rate & 0xf) << 4 | (1 << 1) | ((bits - 1) >> 4))
    info[13] = UInt8(((bits - 1) & 0xf) << 4 | (total >> 32 & 0xf))
    info[14] = UInt8(total >> 24 & 0xff); info[15] = UInt8(total >> 16 & 0xff); info[16] = UInt8(total >> 8 & 0xff); info[17] = UInt8(total & 0xff)
    let comments = ["TITLE=Cherry-coloured Funk", "artist=Cocteau Twins", "ARTIST=ignored, first wins"].map { Array($0.utf8) }
    var vorbis = le32(3) + Array("abc".utf8) + le32(comments.count)
    for c in comments { vorbis += le32(c.count) + c }
    let bytes = Array("fLaC".utf8) + [0x00] + u24(info.count) + info + [0x84] + u24(vorbis.count) + vorbis

    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flac")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(bytes).write(to: url)
    let read = try #require(FLACReader.read(url))
    #expect(read.sampleRate == 96000 && read.bitDepth == 24 && read.duration == 10)
    #expect(read.comments["TITLE"] == "Cherry-coloured Funk" && read.comments["ARTIST"] == "Cocteau Twins")
}

// MARK: Verifier

/// Spectra drawn by hand, in dB per bin, to pin down the three outcomes of `judge`.
private func spectrum(rate: Double, _ level: (Double) -> Float) -> [Float] {
    (0 ..< Verifier.fftSize / 2).map { level(Double($0) * rate / Double(Verifier.fftSize)) }
}

@Test func judgeFindsCliff() {
    // Gentle slope to 16.5 kHz, then nothing: an MP3 128 made into FLAC.
    let db = spectrum(rate: 44100) { hz in hz < 16750 ? -20 - Float(hz / 1000) : -100 }
    guard case let .cutoff(khz) = Verifier.judge(db, sampleRate: 44100) else { Issue.record("no cliff found"); return }
    #expect(abs(khz - 16.5) <= 0.25)
    #expect(Verifier.likelySource(khz) == "MP3 128")
}

@Test func judgePassesGradualRollOff() {
    // Quiet old analog: steep but gradual, the case v1's absolute floor got wrong.
    let db = spectrum(rate: 44100) { hz in hz < 10000 ? -30 : -30 - Float((hz - 10000) / 1000) * 4 }
    #expect(Verifier.judge(db, sampleRate: 44100) == .lossless)
}

/// A spectrum through these levels, 250 Hz apart from 15 kHz up; level below that, and the last one held to the top.
private func spectrum(from15k levels: [Float]) -> [Float] {
    spectrum(rate: 44100) { hz in hz < 14875 ? 0 : levels[min(levels.count - 1, Int((hz - 14875) / 250))] }
}

@Test func judgeFindsCliffWithATail() {
    // Measured on a real fake: the last of the slope isn't the floor, and it used to pass for it.
    let db = spectrum(from15k: [-8, -7, -8, -16, -38, -66, -73, -79, -79, -79, -79, -79, -77, -79, -79, -79, -79, -76, -79])
    guard case let .cutoff(khz) = Verifier.judge(db, sampleRate: 44100) else { Issue.record("no cliff found"); return }
    #expect(abs(khz - 16) <= 0.25)
    #expect(Verifier.likelySource(khz) == "MP3 128")
}

@Test func judgeFindsCliffInAQuietSong() {
    // Noise covers everything 33 dB down, so the cliff ends there: a quiet song through MP3 128.
    let db = spectrum(from15k: [0, -1, -3, -2, 0, -1, -4, -18, -33])
    guard case let .cutoff(khz) = Verifier.judge(db, sampleRate: 44100) else { Issue.record("no cliff found"); return }
    #expect(abs(khz - 16.75) <= 0.25)
}

@Test func judgePassesAFadeIntoHiss() {
    // Falls 7 dB per kHz, then tape hiss: flat above 19 kHz, but no cliff on the way there.
    let db = spectrum(rate: 44100) { hz in hz < 14000 ? 0 : max(-35, -Float((hz - 14000) / 1000) * 7) }
    #expect(Verifier.judge(db, sampleRate: 44100) == .lossless)
    // Still falling at the top: the last steep step has no floor after it.
    let steep = spectrum(rate: 44100) { hz in hz < 20000 ? -10 : -10 - Float((hz - 20000) / 1000) * 25 }
    #expect(Verifier.judge(steep, sampleRate: 44100) == .lossless)
}

@Test func judgeFindsUpsampled() {
    let db = spectrum(rate: 96000) { hz in hz < 22000 ? -20 - Float(hz / 2000) : -130 }
    #expect(Verifier.judge(db, sampleRate: 96000) == .upsampled)
}

/// Noise through AAC's transform and back, its lines rounded to multiples of `step` (nil: left alone), as 16-bit samples
/// that start `skipping` samples into the first block.
private func encoded(blocks: Int, step: Float?, skipping: Int) -> [Float] {
    let n = 1024
    var random = SystemRandomNumberGenerator()
    let wave = (0 ..< 8 * n).map { Float(cos(Double.pi * Double($0) / Double(4 * n))) }
    let window = (0 ..< 2 * n).map { Float(sin(Double.pi * (Double($0) + 0.5) / Double(2 * n))) }
    var out = [Float](repeating: 0, count: (blocks + 1) * n)
    for block in 0 ..< blocks {
        // A block's lines are independent noise, so making them up is the same as transforming noise.
        var sum = [Float](repeating: 0, count: 2 * n)
        for k in stride(from: 100, to: 740, by: 1) {
            var line = Float.random(in: -300 ... 300, using: &random)
            if let step { line = (line / step).rounded() * step }
            if line == 0 { continue }
            // cos(π/1024·(i + ½ + 512)(k + ½)), in steps of π/4096.
            var angle = (2 * k + 1) * (2 * 0 + 1 + n), i = 0
            let turn = 2 * (2 * k + 1)
            while i < 2 * n {
                sum[i] += line * wave[angle & (8 * n - 1)]
                angle += turn
                i += 1
            }
        }
        for i in 0 ..< 2 * n { out[block * n + i] += sum[i] * window[i] * Float(2 / Double(n)).squareRoot() }
    }
    return out.dropFirst(skipping).map { $0.rounded() / 32768 }
}

@Test func blocksGiveAnEncoderAway() throws {
    let fake = try #require(BlockGrid.best([encoded(blocks: 8, step: 250, skipping: 333)], blocks: 2))
    #expect(fake.codec == .aac)
    #expect(fake.score >= BlockGrid.threshold)
    #expect(fake.starts.count == 64 && fake.starts.max() == fake.score)
    // The same made-up music, not rounded.
    let real = try #require(BlockGrid.best([encoded(blocks: 8, step: nil, skipping: 333)], blocks: 2))
    #expect(real.score < BlockGrid.threshold)
    #expect(BlockGrid.best([[Float](repeating: 0, count: 44100)]) == nil)
    #expect(BlockGrid.find([]) == nil)
}

@Test func aFakeWithoutACliffSaysSo() {
    #expect(Verdict.transcode(Verifier.noCliff).label == "Fake · likely MP3, AAC or Ogg")
    var check = Job.TrackCheck(name: "a.flac", state: "done", verdict: .transcode(Verifier.noCliff))
    #expect(check.label == "Fake · likely MP3, AAC or Ogg")
    check.blocks = Job.Blocks(codec: "AAC", starts: [1, 90])
    #expect(check.label == "Fake · likely AAC")
    #expect(!Verifier.hasCliff(Verifier.noCliff))
    #expect(Verifier.hasCliff(20.5))
}

#if canImport(AVFoundation) && canImport(Accelerate)
@Test func unreadableFileIsUnplayable() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flac")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("fLaC not really".utf8).write(to: url)
    #expect(await Verifier.check(url, lossless: true) == .unplayable)
}
#endif

// MARK: Loudness

@Test func replayGainTags() throws {
    let l = try #require(Loudness.parse(["replaygain_track_gain": "-6.54 dB", "REPLAYGAIN_TRACK_PEAK": "0.988525",
                                         "REPLAYGAIN_ALBUM_GAIN": "+1,20 dB", "REPLAYGAIN_ALBUM_PEAK": "1.000000"]))
    #expect(l.trackGain == -6.54)
    #expect(l.trackPeak == 0.988525)
    #expect(l.albumGain == 1.2)
    #expect(l.albumPeak == 1)
    // Opus-style R128: Q7.8 against -23 LUFS, five dB below ReplayGain's reference.
    #expect(Loudness.parse(["R128_TRACK_GAIN": "-1536"])?.trackGain == -1)
    #expect(Loudness.parse(["TITLE": "x"]) == nil)
    #expect(Loudness.parse(["REPLAYGAIN_TRACK_GAIN": "loud"]) == nil)
}

@Test func soundCheck() throws {
    // 0x1F40 = 8000: eight times "leave it alone", so about 9 dB down.
    let l = try #require(Loudness.soundCheck(" 00001F40 00001F40 00003C2E 00003C2E 00024CA8 00024CA8 00007FFF 00007FFF 00024CA8 00024CA8"))
    #expect(abs((l.trackGain ?? 0) + 9.03) < 0.01)
    #expect(l.trackPeak.map { abs($0 - 1) < 0.001 } == true)
}

@Test func loudnessMerges() {
    let tags = Loudness(trackGain: -3)
    let server = Loudness(trackGain: -5, albumGain: -4)
    #expect(tags.merged(with: server) == Loudness(trackGain: -3, albumGain: -4))
}

// MARK: Words

@Test(arguments: [
    "kys", "K.Y.S", "just k y s ok", "k1ll y0urself", "Kill yourself!", "you r4pist", "RÄPE", "spics", "go die, please",
])
func foulWords(text: String) { #expect(Words.areFoul(text)) }

@Test(arguments: [
    "", "Damn, this is fucking good", "Scunthorpe", "Grape soda", "Rapeseed fields", "Therapist", "Spice Girls", "Kill Bill", "1999", "I'd die for this one",
    "Don't go, Diego", "Snigger", "Kim & Ola", "Chinking glasses", "A 5 4 3 2 1", "Pakistan '99", "Negroni", "🎧🎧",
])
func fairWords(text: String) { #expect(!Words.areFoul(text)) }
