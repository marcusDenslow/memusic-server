import Foundation
import MeMusicCore
@testable import MemusicServer
import Testing

/// The song check's judging (AcoustID's answer against a file's tags) and the upgrade finder's idea of "the same
/// album, lossless". No network: AcoustID's replies are the ones its documentation shows.
struct SongCheckTests {
    typealias R = SongCheck.Recording

    /// No key comes with the server: it's off until the owner has added both of theirs.
    @Test func offWithoutBothKeys() {
        for keys in [[:], ["MEMUSIC_ACOUSTID_APP": "a"], ["MEMUSIC_ACOUSTID_KEY": "b"], ["MEMUSIC_ACOUSTID_APP": " ", "MEMUSIC_ACOUSTID_KEY": "b"]] {
            #expect(SongCheck.unavailable(ServerConfig.fromEnvironment(keys))?.contains("--song-check") == true)
        }
    }

    @Test func parsesAcoustIDsAnswer() {
        let ok = Data("""
        {"status": "ok", "results": [{"score": 0.97, "id": "9ff4", "recordings": [
            {"duration": 639, "title": "Lower Your Eyelids to Die With the Sun", "id": "cd2e", "artists": [{"id": "6d7b", "name": "M83"}]},
            {"id": "no-metadata"}]}]}
        """.utf8)
        guard case let .found(recordings) = SongCheck.parse(ok) else { Issue.record("not found"); return }
        #expect(recordings == [R(title: "Lower Your Eyelids to Die With the Sun", artists: ["M83"], score: 0.97)])

        let badKey = Data(#"{"status": "error", "error": {"code": 4, "message": "invalid API key"}}"#.utf8)
        guard case .refused = SongCheck.parse(badKey) else { Issue.record("a bad key should be refused"); return }
        let busy = Data(#"{"status": "error", "error": {"code": 14, "message": "too many requests"}}"#.utf8)
        guard case .failed = SongCheck.parse(busy) else { Issue.record("busy isn't a refusal"); return }
    }

    @Test func theSameSongUnderARemasterTitle() {
        let claim = SongCheck.Claim(title: "Paranoid Android", artists: ["Radiohead"])
        let heard = SongCheck.judge(claim, [R(title: "Paranoid Android (Remastered 2017)", artists: ["Radiohead"], score: 0.93)])
        #expect(heard.state == Job.Heard.same)
    }

    @Test func anyConfidentRecordingWithTheTitleWillDo() {
        // AcoustID knows the sound as a single and as the album take; the album take's title is what the tags say.
        let claim = SongCheck.Claim(title: "Teardrop", artists: ["Massive Attack"])
        let heard = SongCheck.judge(claim, [R(title: "Teardrop (single edit)", artists: ["Massive Attack"], score: 0.9),
                                            R(title: "Teardrop", artists: ["Massive Attack"], score: 0.9)])
        #expect(heard.state == Job.Heard.same)
    }

    @Test func someoneElsesSongIsDifferent() {
        let claim = SongCheck.Claim(title: "Paranoid Android", artists: ["Radiohead"])
        let heard = SongCheck.judge(claim, [R(title: "Wonderwall", artists: ["Oasis"], score: 0.95)])
        #expect(heard.state == Job.Heard.different)
        #expect(heard.title == "Wonderwall")
        #expect(heard.artist == "Oasis")
        #expect(heard.tagged == "Paranoid Android by Radiohead")
    }

    @Test func anotherSongByTheSameArtistIsOnlyMislabelled() {
        let claim = SongCheck.Claim(title: "Airbag", artists: ["Radiohead"])
        let heard = SongCheck.judge(claim, [R(title: "Lucky", artists: ["Radiohead"], score: 0.88)])
        #expect(heard.state == Job.Heard.other)
    }

    @Test func unsureOrUnknownNeverCounts() {
        let claim = SongCheck.Claim(title: "Song", artists: ["Band"])
        #expect(SongCheck.judge(claim, []).state == Job.Heard.unknown)
        #expect(SongCheck.judge(claim, [R(title: "Other", artists: ["Else"], score: 0.3)]).state == Job.Heard.unknown)
    }

    @Test func titlesAndArtistsWrittenDifferently() {
        #expect(SongCheck.sameTitle("Don't Speak", "Dont Speak"))
        #expect(SongCheck.sameTitle("Song - Radio Edit", "Song"))
        #expect(SongCheck.sameTitle("Smells Like Teen Spirit (feat. Nobody)", "Smells Like Teen Spirit"))
        #expect(!SongCheck.sameTitle("Intro", "Introspection"))
        #expect(SongCheck.sameArtist("The Beatles", "Beatles"))
        #expect(SongCheck.sameArtist("Björk", "Bjork"))
        #expect(SongCheck.sameArtist("Simon & Garfunkel", "Simon and Garfunkel"))
        #expect(SongCheck.sameArtist("Clara Schumann", "Clara Wieck-Schumann"))
        #expect(SongCheck.sameArtist("Clara Josephine Wieck Schumann", "Clara Schumann"))
        #expect(!SongCheck.sameArtist("Clara Schumann", "Robert Schumann"))
        #expect(!SongCheck.sameArtist("Oasis", "Radiohead"))
    }

    @Test func whatThrowsACopyOut() {
        func check(_ state: String) -> Job.TrackCheck {
            var c = Job.TrackCheck(name: "x.flac", state: "done", verdict: .lossless)
            c.heard = Job.Heard(state: state, title: "Wonderwall", artist: "Oasis")
            return c
        }
        let same = check(Job.Heard.same), wrong = check(Job.Heard.different), unknown = check(Job.Heard.unknown)
        // A single song that's someone else's.
        #expect(SongCheck.rejects([wrong], kind: .song)?.contains("Wonderwall by Oasis") == true)
        // One odd track in an album is only noted.
        #expect(SongCheck.rejects([wrong] + Array(repeating: same, count: 9), kind: .album) == nil)
        // Two of five known: out.
        #expect(SongCheck.rejects([wrong, wrong, same, same, same, unknown, unknown], kind: .album) != nil)
        // Two of twelve: a couple of mislabelled tracks, not the wrong album.
        #expect(SongCheck.rejects([wrong, wrong] + Array(repeating: same, count: 10), kind: .album) == nil)
        // Nothing heard (no key): nothing to say.
        #expect(SongCheck.rejects([Job.TrackCheck(name: "x", state: "done")], kind: .song) == nil)
    }

    @Test func claimsComeFromTagsOrTheFileName() {
        let candidate = Candidate(id: "c", source: "fake", kind: .album, title: "OK Computer", artist: "Radiohead", files: 12,
                                  bytes: 1, seconds: 1, format: "FLAC", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0,
                                  flags: [], availability: .init(freeSlot: true, queue: 0, speed: 0))
        let tagged = SongCheck.Claim.of(URL(fileURLWithPath: "/x/02 - Paranoid Android.flac"),
                                        tags: ["TITLE": "Paranoid Android", "ARTIST": "Radiohead"], requested: candidate)
        #expect(tagged.title == "Paranoid Android")
        #expect(tagged.artists == ["Radiohead"])
        let untagged = SongCheck.Claim.of(URL(fileURLWithPath: "/x/03 - Subterranean Homesick Alien.flac"), tags: [:], requested: candidate)
        #expect(untagged.title == "Subterranean Homesick Alien")
        #expect(untagged.artists == ["Radiohead"])
    }
}

struct UpgradeMatchTests {
    func candidate(_ title: String, artist: String?, files: Int, tier: Int = 0, flags: [Candidate.Flag] = []) -> Candidate {
        Candidate(id: "c", source: "fake", kind: .album, title: title, artist: artist, files: files, bytes: 1, seconds: 1,
                  format: tier == 0 ? "FLAC" : "MP3", bitDepth: 16, sampleRate: 44100, bitrate: tier == 0 ? nil : 320, tier: tier,
                  flags: flags, availability: .init(freeSlot: true, queue: 0, speed: 0))
    }

    let ok = UpgradeWanted(key: "dir:Music/OK Computer", title: "OK Computer", artist: "Radiohead", tracks: 12, format: "MP3 320")

    @Test func theSameAlbumLossless() {
        #expect(Upgrader.fits(candidate("OK Computer", artist: "Radiohead", files: 12), ok))
        #expect(Upgrader.fits(candidate("OK Computer (Remastered)", artist: "Radiohead", files: 12), ok))
        // A deluxe edition's extras are fine.
        #expect(Upgrader.fits(candidate("OK Computer [Deluxe Edition]", artist: "Radiohead", files: 23), ok))
    }

    @Test func notTheSameOrNotLossless() {
        #expect(!Upgrader.fits(candidate("OK Computer", artist: "Radiohead", files: 12, tier: 1), ok))
        #expect(!Upgrader.fits(candidate("OK Computer", artist: "Radiohead", files: 12, flags: [.tooSmall]), ok))
        // Fewer songs: another release (a sampler, half of it).
        #expect(!Upgrader.fits(candidate("OK Computer", artist: "Radiohead", files: 9), ok))
        #expect(!Upgrader.fits(candidate("OK Computer", artist: "A Tribute Band", files: 12), ok))
        #expect(!Upgrader.fits(candidate("Kid A", artist: "Radiohead", files: 12), ok))
    }

    @Test func bareAlbumNames() {
        #expect(Upgrader.bareAlbum("Nevermind [Deluxe Edition]") == "Nevermind")
        #expect(Upgrader.bareAlbum("Blue (2011 Remaster)") == "Blue")
        #expect(Upgrader.bareAlbum("Heaven or Las Vegas") == "Heaven or Las Vegas")
    }
}
