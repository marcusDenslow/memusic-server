import Foundation
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// What keeps friends decent to each other, and what's only lent for a while.
@Suite struct SafetyTests {
    typealias T = TogetherTests

    @Test func aReportReachesTheOwnerAlone() async throws {
        let w = try await T.world()
        try await T.phones(w) { owner, ola, kim, making async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            let note = ReportRequest(about: "Ola", kind: "note", words: "  Something\nnasty ")
            #expect(try await kim.status(.post, "social/reports", note) == .noContent)
            // The same again isn't news; nor is anybody who isn't there, or yourself, though the answer doesn't tell.
            for body in [note, ReportRequest(about: "Nobody", kind: "name"), ReportRequest(about: "Kim", kind: "name")] {
                #expect(try await kim.status(.post, "social/reports", body) == .noContent)
            }
            #expect(try await kim.status(.post, "social/reports", ReportRequest(about: "Ola", kind: "weather")) == .badRequest)
            // The owner would be the one to read it.
            #expect(try await kim.status(.post, "social/reports", ReportRequest(about: "owner", kind: "behaviour")) == .forbidden)

            let all = try await owner.get([Report].self, "owner/reports"), one = try #require(all.first)
            #expect(all.count == 1 && one.from == "Kim" && one.about == "Ola" && one.kind == "note" && one.words == "Something nasty")
            #expect(try await owner.social().reports == 1)
            for phone in [ola, kim] {
                #expect(try await phone.social().reports == nil)
                #expect(try await phone.status(.get, "owner/reports") == .forbidden)
                #expect(try await phone.status(.delete, "owner/reports/\(one.id)") == .forbidden)
            }
            // Kept over a restart.
            #expect(await Reports(config: w.config, social: w.social).all == all)
            #expect(try await owner.status(.delete, "owner/reports/\(one.id)") == .noContent)
            #expect(try await owner.status(.delete, "owner/reports/\(one.id)") == .notFound)
            #expect(try await owner.social().reports == nil)
        }
    }

    @Test func offTheServerTakesTheReportsAlong() async throws {
        let w = try await T.world()
        try await T.phones(w) { owner, ola, kim, making async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            #expect(try await kim.status(.post, "social/reports", ReportRequest(about: "Ola", kind: "behaviour")) == .noContent)
            // Out of Friends, he can still be dealt with.
            try await ola.send(.put, "social/settings", SocialSettings(on: false))
            #expect(await making.reports.all.count == 1)
            #expect(try await w.auth.removeUser("Ola"))
            await w.social.forget("Ola")
            #expect(await making.reports.all.isEmpty)
        }
    }

    @Test func someWordsArentPassedOn() async throws {
        let w = try await T.world()
        try await T.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola] { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, gifts: true)) }
            let bad = "k.y.s"
            #expect(try await ola.status(.post, "social/gifts", GiftRequest(to: "owner", song: T.song("One"), note: bad)) == .badRequest)
            #expect(try await ola.status(.post, "social/gifts", GiftRequest(to: "owner", song: T.song("One"), note: "Damn good")) != .badRequest)
            #expect(try await ola.status(.post, "social/playlists", SharedPlaylistRequest(name: bad, members: [], songs: [])) == .badRequest)
            #expect(try await ola.status(.post, "social/parcels", ParcelRequest(to: "owner", title: bad, album: false, songs: [T.song("One")])) == .badRequest)
            // An album is called what it's called.
            #expect(try await ola.status(.post, "social/parcels", ParcelRequest(to: "owner", title: bad, artist: "Band", album: true, songs: [T.song("One")])) != .badRequest)
        }
    }

    @Test func aFriendsSongSaysItIsLent() async throws {
        let w = try await T.world()
        try await T.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, gifts: true)) }
            let sent = try JoinTests.decode(ParcelSent.self, try await ola.send(.post, "social/parcels", ParcelRequest(
                to: "owner", title: "Hers", artist: "Band", album: true, songs: [T.song("One"), T.song("Secret")])))
            let got = try await owner.get(Parcel.self, "social/parcels/\(sent.id)")
            // His own isn't; hers is, and on her phone it's simply hers.
            #expect(got.songs.map(\.track?.lent) == [nil, true])
            let hers = try #require(try await ola.album("Hers"))
            #expect(hers.lent == nil)
            #expect(try await ola.tracks(hers.id).allSatisfy { $0.lent == nil })
        }
    }

    @Test func whatWasOnlyForAJamGoesWithIt() async throws {
        let w = try await T.world()
        try await T.phones(w) { owner, ola, kim, making async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            let folder = w.config.lent.appending(path: Catalog.lentName("owner"))
            @Sendable func left() -> Int { ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).count }
            func age(_ minutes: Double) throws {
                for loan in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: w.clock.now - minutes * 60)], ofItemAtPath: loan.path)
                }
            }
            func jam() async throws {
                _ = try await ola.send(.put, "social/air", AirState(song: T.song("Secret"), playing: true, position: 0, jam: AirJam(id: "j1", with: ["owner"])))
            }
            let wanted = LendRequest(to: ["owner"], songs: [T.song("Secret")], passing: true)
            try await jam()
            #expect(try await ola.status(.post, "social/lend", wanted) == .ok)
            #expect(left() == 1)
            // While it's on, it stays however long ago he played it.
            try age(500)
            await making.clearPassing()
            #expect(left() == 1)
            // Over, it has a while yet, and then it's gone. That he plays it again makes no difference.
            #expect(try await ola.status(.delete, "social/air") == .noContent)
            await making.clearPassing()
            #expect(left() == 1)
            w.clock.advance(10 * 60)
            try age(0)
            await making.clearPassing()
            #expect(left() == 1)
            w.clock.advance(5 * 60)
            await making.clearPassing()
            #expect(left() == 0)
            #expect(try await owner.get([FoundSong].self, "social/songs?q=Secret").isEmpty)

            // Sent to him as well, it's as anything that's sent.
            try await jam()
            #expect(try await ola.status(.post, "social/lend", wanted) == .ok)
            for phone in [owner, ola] { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, gifts: true)) }
            #expect(try await ola.status(.post, "social/gifts", GiftRequest(to: "owner", song: T.song("Secret"))) == .noContent)
            #expect(try await ola.status(.post, "social/lend", LendRequest(to: ["owner"], songs: [T.song("Secret")])) == .ok)
            #expect(try await ola.status(.delete, "social/air") == .noContent)
            for _ in 0 ..< 2 {
                await making.clearPassing()
                w.clock.advance(25 * 60)
            }
            await making.clearPassing()
            #expect(left() == 1)
        }
    }

    /// Straight on into somebody else's jam: what the first one was for goes all the same, and what the second is for stays.
    @Test func aSongGoesWithItsOwnJam() async throws {
        let w = try await T.world()
        try await T.phones(w) { owner, ola, kim, making async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            let folder = w.config.lent.appending(path: Catalog.lentName("owner"))
            @Sendable func left() -> Int { ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).count }
            func jam(_ phone: SocialTests.Phone, _ id: String) async throws {
                _ = try await phone.send(.put, "social/air", AirState(song: T.song("Secret"), playing: true, position: 0, jam: AirJam(id: id, with: ["owner"])))
            }
            let wanted = LendRequest(to: ["owner"], songs: [T.song("Secret")], passing: true)
            try await jam(ola, "j1")
            #expect(try await ola.status(.post, "social/lend", wanted) == .ok)
            try await jam(kim, "k1")
            #expect(try await ola.status(.delete, "social/air") == .noContent)
            await making.clearPassing()
            // Her next jam is another one.
            try await jam(ola, "j2")
            w.clock.advance(15 * 60)
            for (phone, id) in [(kim, "k1"), (ola, "j2")] { try await jam(phone, id) }
            await making.clearPassing()
            #expect(left() == 0)
            // Lent for the one that's on, it stays as long as that is.
            #expect(try await ola.status(.post, "social/lend", wanted) == .ok)
            for _ in 0 ..< 2 {
                w.clock.advance(20 * 60)
                try await jam(ola, "j2")
                await making.clearPassing()
            }
            #expect(left() == 1)
        }
    }

    @Test func whatAFriendLentIsntYoursToSend() async throws {
        let w = try await T.world()
        try await T.phones(w) { owner, ola, kim, making async throws in
            for phone in [owner, ola, kim] { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, gifts: true)) }
            let kims = w.config.lent.appending(path: Catalog.lentName("Kim"))
            func sendOn() async throws { #expect(try await owner.status(.post, "social/lend", LendRequest(to: ["Kim"], songs: [T.song("Secret")])) == .ok) }
            // Only for a jam: to nobody.
            _ = try await ola.send(.put, "social/air", AirState(song: T.song("Secret"), playing: true, position: 0, jam: AirJam(id: "j1", with: ["owner"])))
            #expect(try await ola.status(.post, "social/lend", LendRequest(to: ["owner"], songs: [T.song("Secret")], passing: true)) == .ok)
            #expect(try await !owner.get([FoundSong].self, "social/songs?q=Secret").isEmpty)
            try await sendOn()
            #expect(!FileManager.default.fileExists(atPath: kims.path))
            // Sent for good: to somebody Ola sees, as on a playlist they share, and to nobody else.
            #expect(try await ola.status(.post, "social/lend", LendRequest(to: ["owner"], songs: [T.song("Secret")])) == .ok)
            _ = try await ola.send(.put, "social/settings", SocialSettings(on: true, hidden: ["Kim"], gifts: true))
            try await sendOn()
            #expect(!FileManager.default.fileExists(atPath: kims.path))
            _ = try await ola.send(.put, "social/settings", SocialSettings(on: true, gifts: true))
            try await sendOn()
            #expect(FileManager.default.fileExists(atPath: kims.path))
        }
    }
}
