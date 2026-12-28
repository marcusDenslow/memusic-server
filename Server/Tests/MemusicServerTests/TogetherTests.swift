import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// What people make for each other: only between those who see each other, never early, never whose too soon.
@Suite struct TogetherTests {
    typealias Phone = SocialTests.Phone
    typealias World = SocialTests.World

    /// The server of SocialTests, with this built on it and its clock.
    static func phones(_ w: World, _ body: @escaping @Sendable (_ owner: Phone, _ ola: Phone, _ kim: Phone, _ making: Making) async throws -> Void) async throws {
        defer { try? FileManager.default.removeItem(at: w.root) }
        let searches = Searches(sources: []), making = Making(config: w.config, social: w.social, catalog: w.catalog, now: { w.clock.now })
        await making.follow(w.social)
        let router = MemusicServer.routes(
            config: w.config, auth: w.auth, sources: [], searches: searches, pipeline: w.pipeline, importer: w.importer,
            upgrader: Upgrader(config: w.config, auth: w.auth, searches: searches, pipeline: w.pipeline), catalog: w.catalog,
            backups: Backups(config: w.config), trash: w.trash, joins: Joins(config: w.config, auth: w.auth, notifier: nil), social: w.social, making: making)
        try await Application(router: router).test(.router) { client async throws in
            func phone(_ name: String) -> Phone { Phone(client: client, token: w.tokens[name]!) }
            try await body(phone("owner"), phone("Ola"), phone("Kim"), making)
        }
    }

    static func world() async throws -> World {
        try await SocialTests.world { w in
            try SocialTests.album(w.config.library.appending(path: "Band - Shared"), ["One", "Two", "Three"])
            try SocialTests.album(w.ola.appending(path: "Band - Hers"), ["Secret"])
        }
    }

    static func song(_ title: String) -> SongName { SongName(title: title, artist: "Band", seconds: 200) }

    /// It took the whole server down.
    @Test func aLengthNoSongHas() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok) }
            for seconds in [1e300, -1e300, 1e19] {
                let asked = PlayableRequest(to: "owner", songs: [SongName(title: "One", artist: "Band", seconds: seconds)])
                #expect(try await ola.status(.post, "social/playable", asked) == .ok)
            }
        }
    }

    /// Two versions of a song are two songs; the same one again isn't.
    @Test func aLiveVersionIsAnotherSong() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, _, _, _ async throws in
            try await owner.share()
            let made = try JoinTests.decode(SharedPlaylist.self, try await owner.send(.post, "social/playlists", SharedPlaylistRequest(name: "Ours", songs: [Self.song("One")])))
            let after = try JoinTests.decode(SharedPlaylist.self, try await owner.send(.post, "social/playlists/\(made.id)/changes",
                                                                                      [SharedPlaylistChange.add([Self.song("One (Live)"), Self.song("ONE")])]))
            #expect(after.entries.map(\.song.title) == ["One", "One (Live)"])
        }
    }

    /// The phone didn't hear that it had come, and sent it once more.
    @Test func sentTwiceIsSentOnce() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok) }
            let album = ParcelRequest(to: "Ola", title: "Shared", artist: "Band", album: true, note: "Hi", songs: [Self.song("One"), Self.song("Gone")])
            var sent: [ParcelSent] = []
            for _ in 0 ..< 2 {
                #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("One"), note: "This")) == .noContent)
                sent.append(try JoinTests.decode(ParcelSent.self, try await owner.send(.post, "social/parcels", album)))
            }
            #expect(sent[0].id == sent[1].id && sent[0].tickets == sent[1].tickets)
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("One"), note: "And this")) == .noContent)
            let all = try await ola.get(MeMusicCore.Together.self, "social/together")
            #expect(all.parcels?.count == 1 && all.gifts.map(\.note) == ["This", "And this"])
            let ours = SharedPlaylistRequest(name: "Ours", members: ["Ola"], songs: [Self.song("One")])
            for _ in 0 ..< 2 { #expect(try await owner.status(.post, "social/playlists", ours) == .ok) }
            #expect(try await owner.get(MeMusicCore.Together.self, "social/together").playlists.count == 1)
        }
    }

    /// What somebody sent is still there when they've left, but not while the two are hidden from each other.
    @Test func whatWasGivenStays() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok) }
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("One"))) == .noContent)
            func gifts() async throws -> Int { try await ola.get(MeMusicCore.Together.self, "social/together").gifts.count }
            #expect(try await ola.status(.put, "social/settings", SocialSettings(on: true, hidden: ["owner"], gifts: true)) == .ok)
            #expect(try await gifts() == 0)
            #expect(try await ola.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok)
            #expect(try await owner.status(.put, "social/settings", SocialSettings(on: false)) == .ok)
            #expect(try await gifts() == 1)
        }
    }

    /// A name can be given to somebody else. What the first one sent stays with whoever got it, and isn't the second one's.
    @Test func aNameGivenAgainIsSomebodyElse() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, making async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok) }
            #expect(try await ola.status(.post, "social/gifts", GiftRequest(to: "owner", song: Self.song("One"))) == .noContent)
            let sent = try JoinTests.decode(ParcelSent.self, try await ola.send(.post, "social/parcels", ParcelRequest(to: "owner", title: "Shared", album: true, songs: [Self.song("One")])))
            await w.social.forget("Ola")
            #expect(try await ola.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok)
            #expect(try await ola.status(.get, "social/parcels/\(sent.id)") == .notFound)
            #expect(try await ola.status(.delete, "social/parcels/\(sent.id)") == .notFound)
            let hers = try await ola.get(MeMusicCore.Together.self, "social/together"), kept = try await owner.get(MeMusicCore.Together.self, "social/together")
            #expect(hers.parcels?.isEmpty != false && kept.parcels?.map(\.id) == [sent.id] && kept.gifts.count == 1)
        }
    }

    /// What they put on a playlist isn't the next one's by that name either.
    @Test func songsOfSomebodyWhoIsGoneAreNobodys() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, making async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true)) == .ok) }
            let made = try JoinTests.decode(SharedPlaylist.self, try await owner.send(.post, "social/playlists", SharedPlaylistRequest(name: "Ours", members: ["Ola"], songs: [])))
            let path = "social/playlists/\(made.id)/changes"
            #expect(try await ola.status(.post, path, [SharedPlaylistChange.add([Self.song("One")])]) == .ok)
            await w.social.forget("Ola")
            #expect(try await ola.status(.put, "social/settings", SocialSettings(on: true)) == .ok)
            let back = try JoinTests.decode(SharedPlaylist.self, try await owner.send(.post, path, [SharedPlaylistChange.invite("Ola")]))
            #expect(back.card.members == ["owner", "Ola"] && back.entries.count == 1 && back.entries.allSatisfy { $0.by == nil })
            #expect(try await ola.status(.post, path, [SharedPlaylistChange.remove(back.entries[0].id)]) == .forbidden)
            #expect(await making.together.tidy(["owner", "Ola", "Kim"]) == [])
        }
    }

    /// Whoever is in a playlist can't bring in somebody its maker doesn't see.
    @Test func nobodyTheMakerHidIsBroughtIn() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true)) == .ok) }
            let made = try JoinTests.decode(SharedPlaylist.self, try await owner.send(.post, "social/playlists", SharedPlaylistRequest(name: "Ours", members: ["Ola"], songs: [])))
            let path = "social/playlists/\(made.id)/changes"
            #expect(try await owner.status(.put, "social/settings", SocialSettings(on: true, hidden: ["Kim"])) == .ok)
            #expect(try await ola.status(.post, path, [SharedPlaylistChange.invite("Kim")]) == .forbidden)
            #expect(try await kim.status(.get, "social/playlists/\(made.id)") == .notFound)
            #expect(try await owner.status(.put, "social/settings", SocialSettings(on: true)) == .ok)
            #expect(try await ola.status(.post, path, [SharedPlaylistChange.invite("Kim")]) == .ok)
            #expect(try await kim.status(.get, "social/playlists/\(made.id)") == .ok)
        }
    }

    /// Shown as something else, and still themselves: nothing of theirs moves.
    @Test func whatTheOwnerCallsPeople() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true)) == .ok) }
            #expect(try await kim.status(.put, "social/settings", SocialSettings(on: true, hidden: ["Ola"])) == .ok)
            #expect(try await ola.social().called == nil)
            #expect(try await ola.status(.put, "owner/users/Ola/called", NameChange(called: "Boss")) == .forbidden)
            #expect(try await owner.status(.put, "owner/users/Ola/called", NameChange(called: " Olivia  ")) == .noContent)
            #expect(try await owner.status(.put, "owner/users/Kim/called", NameChange(called: "olivia")) == .conflict)
            #expect(try await owner.status(.put, "owner/users/Kim/called", NameChange(called: "ola")) == .conflict)
            #expect(try await owner.status(.put, "owner/users/Nobody/called", NameChange(called: "X")) == .notFound)
            let mine = try await owner.social(), hers = try await ola.social()
            #expect(mine.called == ["Ola": "Olivia"] && mine.people.map(\.name).contains("Ola"))
            #expect(hers.me == "Ola" && hers.called == ["Ola": "Olivia"])
            // Whoever doesn't see her isn't told.
            #expect(try await kim.social().called == nil)
            #expect(try await owner.get([ServerUser].self, "owner/users").first { $0.name == "Ola" }?.called == "Olivia")
            #expect(try await owner.status(.put, "owner/users/Ola/called", NameChange(called: nil)) == .noContent)
            #expect(try await owner.social().called == nil)
        }
    }

    /// The same song once, however it's written and in however many goes; another version is another song.
    @Test func aSongIsOnAPlaylistOnce() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, _, _, _ async throws in
            #expect(try await owner.status(.put, "social/settings", SocialSettings(on: true)) == .ok)
            let made = try JoinTests.decode(SharedPlaylist.self, try await owner.send(.post, "social/playlists",
                SharedPlaylistRequest(name: "Ours", songs: ["Don't Go", "Don’t go", "Don't Go (Live)"].map(Self.song))))
            #expect(made.entries.map(\.song.title) == ["Don't Go", "Don't Go (Live)"])
            let more = try JoinTests.decode(SharedPlaylist.self, try await owner.send(.post, "social/playlists/\(made.id)/changes",
                [SharedPlaylistChange.add(["DON'T GO", "One", "One", "?", "!"].map(Self.song))]))
            #expect(more.entries.map(\.song.title) == ["Don't Go", "Don't Go (Live)", "One", "?", "!"])
        }
    }

    /// What one friend shares isn't handed on by another to somebody the first one has hidden.
    @Test func aFriendsMusicIsntPassedOn() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, kim] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok) }
            let wanted = LendRequest(to: ["Kim"], songs: [Self.song("Secret"), Self.song("One")]), folder = w.config.lent.appending(path: Catalog.lentName("Kim"))
            #expect(try await ola.status(.put, "social/settings", SocialSettings(on: true, music: true, hidden: ["Kim"], gifts: true)) == .ok)
            let found = try await owner.get([FoundSong].self, "social/songs?q=secret")
            #expect(found.count == 1)
            // It has to come from the owner's own phone, if it's there.
            #expect(try JoinTests.decode(LendAnswer.self, try await owner.send(.post, "social/lend", wanted)).tickets.map { $0 != nil } == [true, false])
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
    }

    /// Looked up in one go, and each thing still has its own songs.
    @Test func everythingHasItsOwnSongs() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok) }
            for (title, songs) in [("First", ["One", "Two"]), ("Second", ["Three"])] {
                #expect(try await owner.status(.post, "social/parcels", ParcelRequest(to: "Ola", title: title, album: false, songs: songs.map(Self.song))) == .ok)
            }
            func side(_ titles: [String]) -> [MixtapeRequest.Song] { titles.map { .init(song: Self.song($0)) } }
            for (title, a, b) in [("Tape", ["Two"], ["One", "Three"]), ("Other", [], ["Two"])] {
                #expect(try await owner.status(.post, "social/tapes", MixtapeRequest(to: "Ola", title: title, ink: 0, minutes: 60, a: side(a), b: side(b))) == .ok)
            }
            let all = try await owner.get(MeMusicCore.Together.self, "social/together")
            let parcels = Dictionary(uniqueKeysWithValues: (all.parcels ?? []).map { ($0.title, $0.songs.map(\.title)) })
            #expect(parcels == ["First": ["One", "Two"], "Second": ["Three"]])
            #expect(all.parcels?.allSatisfy { $0.songs.allSatisfy { $0.track != nil } } == true)
            for tape in all.tapes {
                let made = try await owner.get(Mixtape.self, "social/tapes/\(tape.id)")
                #expect(tape.a == made.a && tape.b == made.b && tape.b?.isEmpty == false)
            }
        }
    }

    /// A phone that goes away half way is one thing, a disk that can't be written to another.
    @Test func whatWentWrongWithAnUpload() async throws {
        struct Away: Error {}
        let folder = FileManager.default.temporaryDirectory.appending(path: "upload-\(UUID().uuidString)"), file = folder.appending(path: "song")
        defer { try? FileManager.default.removeItem(at: folder) }
        func request() -> Request {
            let body = AsyncThrowingStream<ByteBuffer, any Error> { $0.yield(ByteBuffer(string: "half")); $0.finish(throwing: Away()) }
            return Request(head: .init(method: .put, scheme: nil, authority: nil, path: "/"), body: .init(asyncSequence: body))
        }
        await #expect { try await Upload.save(request(), to: file, most: 100, spare: 0) } throws: { ($0 as? Refusal)?.reason == .full }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await #expect { try await Upload.save(request(), to: file, most: 100, spare: 0) } throws: { ($0 as? HTTPError)?.status == .requestTimeout }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// One to yourself waits while you're out of Friends, and people who are off the server are cleared away later too.
    @Test func whatLeavingTakesWithIt() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, making async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok) }
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "owner", song: Self.song("One"), opens: w.clock.now + 86400)) == .noContent)
            _ = try await owner.send(.post, "social/playlists", SharedPlaylistRequest(name: "Ours", members: ["Ola"], songs: []))
            for on in [false, true] { #expect(try await owner.status(.put, "social/settings", SocialSettings(on: on, gifts: on)) == .ok) }
            #expect(try await owner.get(MeMusicCore.Together.self, "social/together").sealed.count == 1)
            #expect(await making.together.tidy(["owner"]) == ["Ola"])
            #expect(await making.together.lists.isEmpty)
            #expect(await making.together.tidy(["owner"]) == [])
        }
    }

    /// Right after a restart nobody has said yet that they're on air: that isn't the same as being off.
    @Test func afterARestartOnAirIsntOver() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { try await phone.share() }
            let again = Making(config: w.config, social: w.social, catalog: w.catalog, settling: 30, now: { w.clock.now })
            func why() async -> Refusal.Reason? {
                do { _ = try await again.air.listen(to: "owner", after: nil, as: "Ola"); return nil } catch { return (error as? Refusal)?.reason }
            }
            #expect(await why() == .notYet)
            w.clock.advance(31)
            #expect(await why() == .gone)
        }
    }

    /// Nothing is called done that would be gone after a restart.
    @Test func aChangeThatCouldNotBeKept() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, _, _, _ async throws in
            try await owner.share()
            // Something in the file's way, which writing can't replace.
            try FileManager.default.createDirectory(at: w.config.data.appending(path: "playlists.json/x"), withIntermediateDirectories: true)
            // Nor when it's sent once more, which is the same one.
            for _ in 1 ... 2 { #expect(try await owner.status(.post, "social/playlists", SharedPlaylistRequest(name: "Ours", songs: [])).code == 507) }
            #expect(try await owner.status(.put, "social/week", Self.song("Two")) == .noContent)
        }
    }

    /// The files as they're written today have to be readable by every later version. Add to these, don't change them.
    @Test func filesAsTheyAreToday() async throws {
        let w = try await Self.world()
        let files = [
            "playlists.json": #"[{"id":"p1","members":["owner"],"name":"Ours","songs":[{"at":1,"by":"owner","id":"s1","song":{"artist":"Band","title":"One"}}],"updated":2}]"#,
            "week.json": #"{"closes":99999999999,"now":{"guesses":{},"id":"w1","songs":{"owner":{"artist":"Band","title":"Two"}}},"points":{"owner":3}}"#,
            "gifts.json": #"[{"from":"Ola","id":"g1","note":"Hi","sent":1,"song":{"artist":"Band","title":"One"},"to":"owner"}]"#,
            "tapes.json": #"[{"a":[{"song":{"artist":"Band","title":"One"},"voice":false}],"b":[],"from":"Ola","id":"t1","ink":2,"minutes":60,"off":true,"opened":2,"sent":1,"title":"Yours","to":"owner"}]"#,
            "parcels.json": #"[{"album":true,"artist":"Band","from":"Ola","id":"b1","sent":1,"songs":[{"artist":"Band","title":"One"}],"title":"Shared","to":"owner"}]"#
        ]
        for (name, text) in files { try Data(text.utf8).write(to: w.config.data.appending(path: name)) }
        try await Self.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, gifts: true)) == .ok) }
            let all = try await owner.get(MeMusicCore.Together.self, "social/together")
            #expect(all.playlists.map(\.name) == ["Ours"] && all.week?.mine?.title == "Two" && all.gifts.map(\.note) == ["Hi"])
            #expect(all.tapes.map(\.title) == ["Yours"] && all.parcels?.map(\.title) == ["Shared"])
            #expect(try !FileManager.default.contentsOfDirectory(atPath: w.config.data.path).contains { $0.contains("unreadable") })
        }
    }

    @Test func keptOverARestart() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, _, _, _ async throws in
            try await owner.share()
            _ = try await owner.send(.post, "social/playlists", SharedPlaylistRequest(name: "Ours", songs: [Self.song("One")]))
            #expect(try await owner.status(.put, "social/week", Self.song("Two")) == .noContent)
            let again = Making(config: w.config, social: w.social, catalog: w.catalog, now: { w.clock.now })
            let all = try await again.together.everything(for: "owner")
            #expect(all.playlists.map(\.name) == ["Ours"] && all.week?.mine?.title == "Two")
        }
    }

    @Test func aPlaylistSeveralPeopleAddTo() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            #expect(try await ola.status(.post, "social/playlists", SharedPlaylistRequest(name: "Ours")) == .forbidden)
            for phone in [owner, ola, kim] { try await phone.share() }
            let made = try JoinTests.decode(SharedPlaylist.self, try await ola.send(.post, "social/playlists", SharedPlaylistRequest(
                name: "  Road\ntrip ", members: ["owner", "nobody", "Ola"], songs: [Self.song("One"), Self.song("Secret"), SongName(title: "  ")])))
            #expect(made.card.name == "Road trip" && made.card.maker == "Ola" && made.card.members == ["Ola", "owner"])
            #expect(made.entries.map(\.song.title) == ["One", "Secret"] && made.entries.allSatisfy { $0.by == "Ola" && $0.song.track != nil })
            let path = "social/playlists/\(made.id)"

            // The owner has only the one: hers isn't shared, so it's a name without a song.
            let theirs = try await owner.get(SharedPlaylist.self, path)
            #expect(theirs.entries.map { $0.song.track != nil } == [true, false])
            #expect(try await kim.status(.get, path) == .notFound)
            #expect(try await kim.get(MeMusicCore.Together.self, "social/together").playlists.isEmpty)
            #expect(try await owner.get(MeMusicCore.Together.self, "social/together").playlists.map(\.songs) == [2])
            // On its cover, songs that are in it.
            #expect(made.card.covers.count == 2 && made.card.coverSongs == made.entries.compactMap(\.song.track?.id))

            // Each does one thing; neither undoes the other's.
            func change(_ phone: Phone, _ changes: [SharedPlaylistChange]) async throws -> SharedPlaylist {
                try JoinTests.decode(SharedPlaylist.self, try await phone.send(.post, path + "/changes", changes))
            }
            _ = try await change(owner, [.add([Self.song("Two"), Self.song("One")]), .rename("Trip")])
            let after = try await change(ola, [.move(made.entries[1].id, before: made.entries[0].id), .invite("Kim"), .remove("gone")])
            #expect(after.entries.map(\.song.title) == ["Secret", "One", "Two"] && after.card.name == "Trip" && after.card.members == ["Ola", "owner", "Kim"])
            #expect(after.entries.last?.by == "owner")

            // Out goes your own song; whoever made it takes out any, and people too.
            #expect(try await owner.status(.post, path + "/changes", [SharedPlaylistChange.remove(after.entries[0].id)]) == .forbidden)
            #expect(try await owner.status(.post, path + "/changes", [SharedPlaylistChange.expel("Kim")]) == .forbidden)
            #expect(try await change(owner, [.remove(after.entries[2].id)]).entries.count == 2)
            #expect(try await change(ola, [.expel("Kim")]).card.members == ["Ola", "owner"])
            #expect(try await kim.status(.get, path) == .notFound)

            // Hidden from each other: the names go, the playlist stays.
            try await owner.share(hidden: ["Ola"])
            let hiding = try await owner.get(SharedPlaylist.self, path)
            #expect(hiding.card.members == ["owner"] && hiding.card.maker == "" && hiding.entries.allSatisfy { $0.by == nil })
            try await owner.share()

            // She leaves Friends: it's the next one's.
            _ = try await ola.send(.put, "social/settings", SocialSettings())
            #expect(try await owner.get(SharedPlaylist.self, path).card.maker == "owner")
            #expect(try await owner.status(.delete, path) == .noContent)
            #expect(try await owner.status(.get, path) == .notFound)
        }
    }

    @Test func songsAreFoundByTheirNamesAndOnlyYourOwn() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, _, _ async throws in
            func find(_ phone: Phone, _ words: String) async throws -> [String] {
                try await phone.get([FoundSong].self, "social/songs?q=" + words.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!).map(\.title)
            }
            #expect(try await find(owner, "tWo") == ["Two"])
            #expect(try await find(owner, " two  band ") == ["Two"])
            #expect(try await find(owner, "band").sorted() == ["One", "Three", "Two"])
            // Hers is hers.
            #expect(try await find(owner, "secret").isEmpty)
            #expect(try await find(ola, "sécret") == ["Secret"])
            #expect(try await find(ola, " ").isEmpty)
            let one = try #require(try await owner.get([FoundSong].self, "social/songs?q=one").first)
            #expect(one.track != nil && one.albumID != nil)
        }
    }

    @Test func songOfTheWeek() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, making async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            func week(_ phone: Phone) async throws -> SongWeek { try #require(try await phone.get(MeMusicCore.Together.self, "social/together").week) }
            #expect(try await week(owner).closes > w.clock.now)
            #expect(try await week(owner).last == nil)
            let closes = Date(timeIntervalSince1970: try await week(owner).closes), parts = Calendar.current.dateComponents([.weekday, .hour, .minute], from: closes)
            #expect(parts.weekday == 2 && parts.hour == 0 && parts.minute == 0)

            #expect(try await owner.status(.put, "social/week", Self.song("Three")) == .noContent)
            #expect(try await owner.status(.put, "social/week", Self.song("One")) == .noContent) // instead of the first
            #expect(try await ola.status(.put, "social/week", Self.song("Two")) == .noContent)
            #expect(try await kim.status(.put, "social/week", Self.song("Three")) == .noContent)
            // Who's in, and not a word of what, anywhere in the answer.
            let raw = String(buffer: try await owner.send(.get, "social/together").body)
            #expect(try await week(owner).players == ["Kim", "Ola", "owner"])
            #expect(try await week(owner).mine?.title == "One")
            #expect(!raw.contains("Two") && !raw.contains("Three"))

            w.clock.advance(7 * 86400)
            let round = try #require(try await week(owner).last)
            #expect(round.songs.count == 3 && round.people == ["Kim", "Ola"] && !round.told)
            #expect(round.songs.filter { $0.by != nil }.map(\.song.title) == ["One"])
            #expect(try await week(owner).mine == nil)
            func id(_ title: String) throws -> String { try #require(round.songs.first { $0.song.title == title }).id }

            // One right, one wrong; the first answer counts, and only then are they told.
            let guesses = WeekGuesses(round: round.id, who: [try id("Two"): "Ola", try id("Three"): "Ola", try id("One"): "Kim"])
            #expect(try await owner.status(.post, "social/week/guesses", guesses) == .noContent)
            #expect(try await owner.status(.post, "social/week/guesses", WeekGuesses(round: round.id, who: [try id("Two"): "Ola", try id("Three"): "Kim"])) == .noContent)
            let told = try await week(owner)
            #expect(told.last?.told == true && told.last?.songs.first { $0.song.title == "Three" }?.by == "Kim")
            #expect(told.last?.songs.first { $0.song.title == "Three" }?.guess == "Ola" && told.scores == [.init(user: "owner", points: 1)])
            #expect(try await week(ola).last?.told == false)
            #expect(try await week(ola).scores.map(\.points) == [1])

            // A week nobody put anything in leaves the last one up. Two people: nothing to guess.
            w.clock.advance(14 * 86400)
            #expect(try await week(owner).last?.id == round.id)
            for (phone, title) in [(owner, "One"), (ola, "Two")] { #expect(try await phone.status(.put, "social/week", Self.song(title)) == .noContent) }
            w.clock.advance(7 * 86400)
            await making.together.tidy(await w.social.everyone())
            let two = try #require(try await week(owner).last)
            #expect(two.told && two.songs.allSatisfy { $0.by != nil })
            #expect(try await owner.status(.post, "social/week/guesses", guesses) == .notFound)
        }
    }

    @Test func aSongWithANoteAndNeverEarly() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            func on(_ phone: Phone, hidden: [String] = []) async throws { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, hidden: hidden, gifts: true)) }
            func all(_ phone: Phone) async throws -> MeMusicCore.Together { try await phone.get(MeMusicCore.Together.self, "social/together") }
            try await on(owner)
            try await ola.share()
            // She doesn't take any; and somebody who doesn't can't send.
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("One"))) == .notFound)
            #expect(try await ola.status(.post, "social/gifts", GiftRequest(to: "owner", song: Self.song("One"))) == .forbidden)
            try await on(ola)
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("One"), note: "For the\ndrive home")) == .noContent)
            let gift = try #require(try await all(ola).gifts.first)
            #expect(gift.from == "owner" && gift.note == "For the drive home" && gift.song.track != nil && gift.opened == nil)
            #expect(try await owner.status(.delete, "social/gifts/\(gift.id)") == .notFound)
            #expect(try await ola.status(.delete, "social/gifts/\(gift.id)") == .noContent)
            #expect(try await all(ola).gifts.isEmpty)

            // On a date: nothing to her before it, and to whoever sent it only when it opens.
            let day = w.clock.now + 30 * 86400
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("Gone By Then"), note: "Told you", opens: day)) == .noContent)
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "owner", song: Self.song("Two"), note: "Dear me", opens: day + 10)) == .noContent)
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "owner", song: Self.song("Two"))) == .badRequest)
            #expect(try await all(ola) == MeMusicCore.Together(week: all(ola).week, parcels: []))
            #expect(try await all(owner).sealed.map(\.to) == ["Ola", "owner"])
            for phone in [owner, ola] {
                let raw = String(buffer: try await phone.send(.get, "social/together").body)
                #expect(!raw.contains("Told you") && !raw.contains("Dear me") && !raw.contains("Gone By Then"))
            }
            w.clock.advance(30 * 86400 + 1)
            let opened = try #require(try await all(ola).gifts.first)
            #expect(opened.note == "Told you" && opened.song.track == nil && opened.opened == day)
            #expect(try await all(owner).sealed.map(\.to) == ["owner"])
            w.clock.advance(20)
            #expect(try await all(owner).gifts.map(\.note) == ["Dear me"])

            // Hidden meanwhile: it isn't there; and back again when they aren't.
            try await on(ola, hidden: ["owner"])
            #expect(try await all(ola).gifts.isEmpty)
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("One"))) == .notFound)
            try await on(ola)
            #expect(try await all(ola).gifts.count == 1)
        }
    }

    @Test func aMixtapeComesWrapped() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, gifts: true)) }
            func all(_ phone: Phone) async throws -> [Mixtape] { try await phone.get(MeMusicCore.Together.self, "social/together").tapes }
            func put(_ phone: Phone, _ path: String, _ bytes: [UInt8]) async throws -> HTTPResponse.Status {
                try await phone.client.execute(uri: "/v1/" + path, method: .put, headers: JoinTests.bearer(phone.token), body: ByteBuffer(bytes: bytes)).status
            }
            #expect(try await ola.get([Bool].self, "social/together", or: PlayableRequest(to: "owner", songs: [Self.song("One"), Self.song("Secret")])) == [true, false])
            let request = MixtapeRequest(to: "owner", title: "For the drive", ink: 3, minutes: 60, a: [.init(song: Self.song("One"), note: "This first")], b: [.init(song: Self.song("Two"))])
            let tape = try JoinTests.decode(Mixtape.self, try await ola.send(.post, "social/tapes", request)), path = "social/tapes/\(tape.id)"
            let sound = [UInt8](repeating: 0, count: 4) + Array("ftypM4A ".utf8) + [1, 2, 3, 4, 5]
            #expect(try await put(ola, path + "/voices/a0", sound) == .noContent)
            #expect(try await put(ola, path + "/voices/a1", sound) == .notFound)
            #expect(try await put(ola, path + "/voices/b0", Array("<html>hello there</html>".utf8)) == .badRequest)
            #expect(try await put(owner, path + "/voices/b0", sound) == .notFound)
            // Not off yet: nobody hears of it.
            #expect(try await all(owner).isEmpty)
            #expect(try await owner.status(.get, path) == .notFound)
            #expect(try await ola.status(.post, path + "/send") == .noContent)
            #expect(try await put(ola, path + "/voices/b0", sound) == .notFound)

            let wrapped = try #require(try await all(owner).first)
            #expect(wrapped.from == "Ola" && wrapped.title == "For the drive" && wrapped.a == nil && wrapped.b == nil && wrapped.opened == nil)
            #expect(!String(buffer: try await owner.send(.get, "social/together").body).contains("This first"))
            #expect(try await owner.status(.get, path + "/voices/a0") == .notFound)
            #expect(try await all(kim).isEmpty)
            #expect(try await kim.status(.post, path + "/open") == .notFound)

            #expect(try await owner.status(.post, path + "/open") == .noContent)
            let open = try await owner.get(Mixtape.self, path)
            #expect(open.a?.first?.note == "This first" && open.a?.first?.voice == true && open.b?.first?.song.track != nil && open.heard == nil)
            #expect(Array(buffer: try await owner.send(.get, path + "/voices/a0").body) == sound)
            #expect(try await owner.status(.post, path + "/heard") == .noContent)
            #expect(try await all(ola).first?.heard == w.clock.now)
            #expect(try await owner.status(.delete, path) == .noContent)
            #expect(try await all(ola).isEmpty)
            #expect(!SocialTests.exists(w.config.data.appending(path: "voices/\(tape.id)")))
        }
    }

    @Test func onAirAtTheSamePlace() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola] { try await phone.share() }
            #expect(try await owner.status(.get, "social/air/Ola") == .notFound)
            let on = AirState(song: Self.song("One"), playing: true, position: 10)
            #expect(try await ola.get([String].self, "social/air", put: on) == [])
            #expect(try await owner.social().people.first?.air == true)
            w.clock.advance(5)
            let now = try await owner.get(AirNow.self, "social/air/Ola")
            #expect(now.song?.track != nil && now.playing && now.position == 15 && now.listeners == ["owner"])
            #expect(try await ola.get([String].self, "social/air", put: AirState(song: Self.song("One"), playing: true, position: 15.2)) == ["owner"])

            // The same place told again isn't news; a skip is, at once, to whoever's waiting for one.
            async let next = owner.get(AirNow.self, "social/air/Ola?after=\(now.version)")
            try await Task.sleep(for: .milliseconds(120))
            _ = try await ola.send(.put, "social/air", AirState(song: Self.song("Secret"), playing: true, position: 0))
            let got = try await next
            #expect(got.version != now.version && got.song?.title == "Secret" && got.song?.track == nil)

            // What's next comes along as each has it, and changing it is news.
            _ = try await ola.send(.put, "social/air", AirState(song: Self.song("One"), playing: true, position: 0, queue: [AirRow(id: "a", song: Self.song("Secret")), AirRow(id: "b", song: Self.song("One"))]))
            let ahead = try await owner.get(AirNow.self, "social/air/Ola")
            #expect(ahead.queue?.map(\.song.title) == ["Secret", "One"] && ahead.queue?.map(\.id) == ["a", "b"] && ahead.queue?.map { $0.song.track != nil } == [false, true])
            _ = try await ola.send(.put, "social/air", AirState(song: Self.song("One"), playing: true, position: 0, queue: []))
            #expect(try await owner.get(AirNow.self, "social/air/Ola").version != ahead.version)

            // Gone their own way, they aren't listening any more, however often they look whether she's still on. Not even
            // with a question that was still waiting when they went.
            async let waiting = owner.get(AirNow.self, "social/air/Ola?after=\(try await owner.get(AirNow.self, "social/air/Ola").version)")
            try await Task.sleep(for: .milliseconds(120))
            #expect(try await owner.status(.delete, "social/air/Ola") == .noContent)
            #expect(try await owner.get(AirNow.self, "social/air/Ola?apart=1").listeners == [])
            #expect(try await ola.get([String].self, "social/air", put: on) == [])
            _ = try await waiting
            #expect(try await ola.get([String].self, "social/air", put: on) == [])

            #expect(try await kim.status(.get, "social/air/Ola") == .notFound)
            #expect(try await kim.status(.get, "social/air/Ola?apart=1") == .notFound)
            w.clock.advance(AirState.heartbeat * 3 + 1)
            #expect(try await owner.status(.get, "social/air/Ola") == .notFound)
            // A private session takes them off at once, not when the station has gone quiet.
            #expect(try await ola.status(.put, "social/air", on) == .ok)
            #expect(try await owner.status(.get, "social/air/Ola") == .ok)
            try await ola.share(paused: true)
            #expect(try await owner.status(.get, "social/air/Ola") == .notFound)
            #expect(try await ola.status(.put, "social/air", on) == .forbidden)
        }
    }

    @Test func aJamIsOneQueueForEveryoneInIt() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola] { try await phone.share() }
            func jam(_ rows: [AirRow<SongName>] = [], added: Int = 0) -> AirState {
                AirState(song: Self.song("One"), playing: true, position: 0, queue: rows, jam: AirJam(id: "j1", by: "Kim", added: added, list: "Shared"))
            }
            // On air alone isn't one.
            _ = try await ola.send(.put, "social/air", AirState(song: Self.song("One"), playing: true, position: 0))
            #expect(try await owner.status(.post, "social/air/Ola/songs", [Self.song("One")]) == .notFound)
            #expect(try await ola.status(.get, "social/air") == .notFound)
            _ = try await ola.send(.put, "social/air", jam([AirRow(id: "a", song: Self.song("Two"), by: "owner"), AirRow(id: "b", song: Self.song("One"), by: "Kim")], added: 9))
            #expect(try await owner.social().people.first?.jam == "j1")
            let now = try await owner.get(AirNow.self, "social/air/Ola")
            // Who put on what, but nobody they can't see.
            #expect(now.jam == AirJam(id: "j1", added: 2, list: "Shared") && now.queue?.map(\.by) == ["owner", nil])

            // Her phone hears of it at once: who came, then what they want. What it hasn't said it has done, it's told again.
            let desk = try await ola.get(JamDesk.self, "social/air")
            #expect(desk.asks.isEmpty && desk.listeners == ["owner"])
            async let asked = ola.get(JamDesk.self, "social/air?after=\(desk.version)")
            try await Task.sleep(for: .milliseconds(120))
            #expect(try JoinTests.decode(JamAnswer.self, try await owner.send(.post, "social/air/Ola/songs", [Self.song("Two"), Self.song("Nowhere")])).missing
                == [.init(title: "Nowhere", who: ["Ola"])])
            let got = try await asked
            #expect(got.asks.map(\.by) == ["owner"] && got.asks.first?.add?.map(\.title) == ["Two"] && got.version > desk.version)
            #expect(try await ola.get(JamDesk.self, "social/air?after=\(desk.version)").asks == got.asks)
            #expect(try await owner.status(.delete, "social/air/Ola/songs/a") == .noContent)
            let more = try await ola.get(JamDesk.self, "social/air?after=\(got.version)")
            #expect(more.asks.map(\.takeOut) == ["a"])

            // Told again where she is, or what's next, she keeps what was asked. Another jam starts without it.
            _ = try await ola.send(.put, "social/air", jam())
            #expect(try await ola.get(JamDesk.self, "social/air").asks == more.asks)

            // Hers: the owner can't play it. It's on her own queue already, so nobody's asked for it.
            #expect(try JoinTests.decode(JamAnswer.self, try await ola.send(.post, "social/air/Ola/songs", [Self.song("Secret"), Self.song("One")])).missing
                == [.init(title: "Secret", who: ["owner"])])
            #expect(try await ola.get(JamDesk.self, "social/air").asks == more.asks)
            #expect(try await kim.status(.post, "social/air/Ola/songs", [Self.song("One")]) == .notFound)

            // Paused and in a pocket it isn't over; playing and gone quiet, it is.
            var still = jam()
            still.playing = false
            _ = try await ola.send(.put, "social/air", still)
            w.clock.advance(120)
            #expect(try await owner.status(.get, "social/air/Ola") == .ok)
            _ = try await ola.send(.put, "social/air", jam())
            w.clock.advance(AirState.heartbeat * 3 + 1)
            #expect(try await owner.status(.post, "social/air/Ola/songs", [Self.song("One")]) == .notFound)
            _ = try await ola.send(.put, "social/air", jam())
            #expect(try await ola.get(JamDesk.self, "social/air").asks.isEmpty)
        }
    }

    @Test func onlyThoseAskedIntoAJamHearOfIt() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            func news(_ phone: Phone) async throws -> Int { try await phone.get(SocialNews.self, "social/news").version }
            func jam(_ with: [String], open: Bool? = nil) -> AirState {
                AirState(song: Self.song("One"), playing: true, position: 0, queue: [AirRow(id: "a", song: Self.song("Two"), by: "owner")], jam: AirJam(id: "j1", added: 1, with: with, open: open))
            }
            func ofOla(_ phone: Phone) async throws -> SocialPerson? { try await phone.social().people.first { $0.name == "Ola" } }
            let before = (try await news(owner), try await news(kim))
            _ = try await ola.send(.put, "social/air", jam(["owner", "nobody"]))
            #expect(try await news(owner) != before.0)
            #expect(try await news(kim) == before.1)
            #expect(try await ofOla(owner)?.jam == "j1")
            // To Kim she isn't on air at all.
            let hers = try await ofOla(kim)
            #expect(hers?.jam == nil && hers?.air != true)
            #expect(try await kim.status(.get, "social/air/Ola") == .notFound)
            #expect(try await kim.status(.post, "social/air/Ola/songs", [Self.song("One")]) == .notFound)
            #expect(try await owner.get(AirNow.self, "social/air/Ola").jam == AirJam(id: "j1", added: 1))

            // Asked in later: told then, and the others not again.
            let asked = try await news(owner)
            _ = try await ola.send(.put, "social/air", jam(["owner", "Kim"]))
            #expect(try await news(kim) != before.1)
            #expect(try await news(owner) == asked)
            #expect(try await ofOla(kim)?.jam == "j1")

            // On air before it, she still is to the others, who hear nothing of a jam.
            _ = try await ola.send(.put, "social/air", jam(["owner"], open: true))
            let along = try await kim.get(AirNow.self, "social/air/Ola")
            #expect(along.jam == nil && along.song?.title == "One" && along.queue?.first?.by == nil)
            #expect(try await ofOla(kim)?.air == true)
            #expect(try await ola.get(JamDesk.self, "social/air").listeners == ["owner"])
        }
    }

    @Test func aJamCanBeSteeredByOthersOnceTheHostSaysSo() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            #expect(try await ola.get(ServerInfo.self, "info").features?.contains("steer") == true)
            func jam(by: String? = nil, steer: Bool? = nil, on: String? = "x", did: JamDid? = nil) -> AirState {
                AirState(song: Self.song("One"), playing: true, position: 0, queue: [AirRow(id: "a", song: Self.song("Two"))],
                         jam: AirJam(id: "j1", by: by, with: ["owner"], on: on, steer: steer, did: did))
            }
            func asks() async throws -> [JamMove?] { try await ola.get(JamDesk.self, "social/air").asks.map(\.move) }
            let skip = JamMove(on: "x", skip: true), back = JamMove(on: "x", back: false), move = JamMove(on: "x", song: "a", before: "b")
            // An app that knows nothing of it isn't asked.
            _ = try await ola.send(.put, "social/air", jam(steer: true, on: nil))
            #expect(try await owner.status(.post, "social/air/Ola/moves", skip) == .badRequest)
            // Not allowed, also not for a song of their own.
            _ = try await ola.send(.put, "social/air", jam(by: "owner"))
            for one in [skip, back, move] { #expect(try await owner.status(.post, "social/air/Ola/moves", one) == .forbidden) }
            #expect(try await asks().isEmpty)
            // Allowed, everything goes to her phone. Not from somebody who isn't in it.
            _ = try await ola.send(.put, "social/air", jam(steer: true, did: JamDid(number: 1, by: "owner", what: "skip", title: "One")))
            let now = try await owner.get(AirNow.self, "social/air/Ola")
            #expect(now.jam?.steer == true && now.jam?.on == "x" && now.jam?.did == JamDid(number: 1, by: "owner", what: "skip", title: "One"))
            for one in [skip, back, move] { #expect(try await owner.status(.post, "social/air/Ola/moves", one) == .noContent) }
            #expect(try await asks() == [skip, back, move])
            #expect(try await kim.status(.post, "social/air/Ola/moves", skip) == .notFound)
        }
    }

    @Test func aReactionReachesEveryoneInTheJam() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            #expect(try await ola.get(ServerInfo.self, "info").features?.contains("reactions") == true)
            let to = "social/air/Ola/reactions", heart = JamReaction(what: JamReaction.all[0]), fire = JamReaction(what: JamReaction.all[1])
            func jam() -> AirState { AirState(song: Self.song("One"), playing: true, position: 0, jam: AirJam(id: "j1", with: ["owner"])) }
            func sent(_ all: [JamReaction]?) -> [String] { (all ?? []).map { "\($0.by ?? "") \($0.what)" } }
            _ = try await ola.send(.put, "social/air", jam())
            // Asked in and not there yet, or not asked: neither has anything to say.
            #expect(try await owner.status(.post, to, heart) == .notFound)
            #expect(try await kim.status(.post, to, heart) == .notFound)
            var now = try await owner.get(AirNow.self, "social/air/Ola")
            #expect(now.reactions == [])
            let desk = try await ola.get(JamDesk.self, "social/air"), version = now.version

            // Both are answered at once, the host and the other, while they're waiting for something to happen.
            async let host = ola.get(JamDesk.self, "social/air?after=\(desk.version)")
            async let guest = owner.get(AirNow.self, "social/air/Ola?after=\(version)")
            try await Task.sleep(for: .milliseconds(200))
            #expect(try await owner.status(.post, to, heart) == .noContent)
            let (atHost, atGuest) = (try await host, try await guest)
            #expect(sent(atHost.reactions) == ["owner ❤️"] && sent(atGuest.reactions) == ["owner ❤️"])
            // The host's own, and what's newer has the higher number. What's on stays through it.
            #expect(try await ola.status(.post, to, fire) == .noContent)
            _ = try await ola.send(.put, "social/air", jam())
            now = try await owner.get(AirNow.self, "social/air/Ola?after=\(atGuest.version)")
            #expect(sent(now.reactions) == ["owner ❤️", "Ola 🔥"])
            #expect(try #require(now.reactions?.last?.number) > #require(now.reactions?.first?.number))
            #expect(sent(try await ola.get(JamDesk.self, "social/air?after=\(atHost.version)").reactions).count == 2)

            // It's one of five, not a way to write, and not without end.
            #expect(try await owner.status(.post, to, JamReaction(what: "hello")) == .badRequest)
            for _ in 1 ..< JamReaction.most { #expect(try await owner.status(.post, to, heart) == .noContent) }
            #expect(try await owner.status(.post, to, heart) == .conflict)
            w.clock.advance(JamReaction.kept + 1)
            #expect(try await owner.get(AirNow.self, "social/air/Ola").reactions == [])
            #expect(try await owner.status(.post, to, heart) == .noContent)
        }
    }

    @Test func whoLeftOrSaidNoCanBeAskedAgain() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            func news(_ phone: Phone) async throws -> Int { try await phone.get(SocialNews.self, "social/news").version }
            func jam(_ again: [String: Int]? = nil) -> AirState {
                AirState(song: Self.song("One"), playing: true, position: 0, jam: AirJam(id: "j1", with: ["owner", "Kim"], again: again))
            }
            func seen(_ phone: Phone) async throws -> String? { try await phone.social().people.first { $0.name == "Ola" }?.jam }
            _ = try await ola.send(.put, "social/air", jam())
            _ = try await owner.get(AirNow.self, "social/air/Ola")
            #expect(try await seen(owner) == "j1")
            // The app was closed: nobody says so, but after a while they aren't in it.
            w.clock.advance(41)
            _ = try await ola.send(.put, "social/air", jam())
            #expect(try await ola.get(JamDesk.self, "social/air").listeners.isEmpty)
            let before = (try await news(owner), try await news(kim))
            _ = try await ola.send(.put, "social/air", jam(["owner": 1]))
            // Told anew, as of another jam, and only them. How often isn't anybody else's business.
            #expect(try await news(owner) != before.0)
            #expect(try await news(kim) == before.1)
            #expect(try await seen(owner) == "j1/1")
            #expect(try await seen(kim) == "j1")
            #expect(try await owner.get(AirNow.self, "social/air/Ola").jam?.again == nil)
            let told = try await news(owner)
            _ = try await ola.send(.put, "social/air", jam(["owner": 1]))
            #expect(try await news(owner) == told)
            #expect(try await ola.get(JamDesk.self, "social/air").listeners == ["owner"])
        }
    }

    /// The same recording is on two albums here, each with its own cover: the others hear it off the one it's played from.
    @Test func aSongOnTwoAlbumsIsTheOneThatsPlayed() async throws {
        let w = try await SocialTests.world { w in
            try SocialTests.album(w.config.library.appending(path: "Band - Aaa"), ["Twin"])
            try SocialTests.album(w.config.library.appending(path: "Band - Mmm"), ["Twin", "Twin (Live)"])
            try SocialTests.album(w.config.library.appending(path: "Band - Zed 2- Late"), ["Twin"])
        }
        try await Self.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { try await phone.share() }
            let copies = try await owner.get([FoundSong].self, "social/songs?q=twin")
            #expect(copies.count == 4)
            func heard(_ title: String, _ album: String?) async throws -> FoundSong? {
                var song = copies[0]
                (song.title, song.album) = (title, album)
                let name = SongName(title: title, artist: "Band", album: album, seconds: song.seconds)
                _ = try await ola.send(.put, "social/air", AirState(song: name, playing: true, position: 0))
                return try await owner.get(AirNow.self, "social/air/Ola").song
            }
            for copy in copies {
                let there = try await heard(copy.title, copy.album)
                #expect(there?.track?.id == copy.track?.id && there?.albumID == copy.albumID, "\(copy.title), \(copy.album ?? "")")
            }
            // As the tags have it, and the folder can't.
            let late = copies.first { $0.album?.hasPrefix("Zed") == true }
            #expect(try await heard("Twin", "ZED 2: Late")?.albumID == late?.albumID)
            // From an album that isn't here, or without saying which, it's still found.
            #expect(try await heard("Twin", "Elsewhere")?.track?.title == "Twin")
            #expect(try await heard("Twin", nil)?.track?.title == "Twin")
        }
    }

    /// The server has the song, only not off the album it's played from: it does till the right one has come.
    @Test func inAJamTheCopyThatsPlayedGoesToEveryone() async throws {
        let w = try await SocialTests.world { w in
            try SocialTests.album(w.config.library.appending(path: "Band - Aaa"), ["Twin"])
            try SocialTests.album(w.ola.appending(path: "Band - Hers"), ["Secret", "Twin"])
        }
        try await Self.phones(w) { owner, ola, _, _ async throws in
            for phone in [owner, ola] { try await phone.share() }
            func name(_ album: String?, _ seconds: Double) -> SongName { SongName(title: "Twin", artist: "Band", album: album, seconds: seconds) }
            func heard(_ song: SongName) async throws -> FoundSong? {
                _ = try await ola.send(.put, "social/air", AirState(song: song, playing: true, position: 0, jam: AirJam(id: "j1", with: ["owner"])))
                return try await owner.get(AirNow.self, "social/air/Ola").song
            }
            func lend(_ song: SongName, exact: Bool? = true) async throws -> LendAnswer {
                try JoinTests.decode(LendAnswer.self, try await ola.send(.post, "social/lend", LendRequest(to: ["owner"], songs: [song], passing: true, exact: exact)))
            }
            // Off the same album and as long, give or take how a phone measures it.
            #expect(try await heard(name("aaa", 201))?.exact == true)
            #expect(try await lend(name("Aaa", 201)) == LendAnswer(tickets: [nil], spare: [false]))
            // Another edit of it isn't it, for an older app neither.
            let edit = try await heard(name("Aaa", 204))
            #expect(edit?.track == nil && edit?.exact == false)
            #expect(try await lend(name("Aaa", 204), exact: nil).tickets != [nil])

            // Only on her phone, off another album. An older app gets by with what there is.
            let zed = name("Zed", 200.4), near = try await heard(zed)
            #expect(near?.track != nil && near?.exact == false)
            #expect(try await lend(zed, exact: nil).tickets == [nil])
            let answer = try await lend(zed), ticket = try #require(answer.tickets[0])
            #expect(answer.spare == [true])
            let file = w.root.appending(path: "phone/Twin.flac")
            try SocialTests.song(file, "Twin", album: "Zed")
            let sent = try await ola.client.execute(uri: "/v1/social/lend/\(ticket)?name=Twin.flac", method: .put, headers: JoinTests.bearer(ola.token), body: ByteBuffer(data: try Data(contentsOf: file)))
            #expect(sent.status == .noContent)
            let there = try await heard(zed)
            #expect(there?.exact == true && there?.track?.lent == true && there?.albumID != near?.albumID)
            #expect(try await lend(zed).tickets == [nil])
            // She has renamed the album on her phone: it's what she calls it that counts, once it's sent.
            let renamed = name("My mix", 200)
            #expect(try await heard(renamed)?.exact == false)
            let again = try #require(try await lend(renamed).tickets[0])
            _ = try await ola.client.execute(uri: "/v1/social/lend/\(again)?name=Twin.flac", method: .put, headers: JoinTests.bearer(ola.token), body: ByteBuffer(data: try Data(contentsOf: file)))
            #expect(try await heard(renamed)?.exact == true)

            // In her own folder on the server: it's his to hear without her phone sending anything.
            let hers = name("Hers", 200)
            #expect(try await heard(hers)?.exact == false)
            #expect(try await lend(hers).tickets == [nil])
            #expect(try await heard(hers)?.exact == true)
            // Nothing to play till it comes.
            let new = try await lend(SongName(title: "New", artist: "Band", album: "Zed", seconds: 100))
            #expect(new.tickets != [nil] && new.spare == [false])
        }
    }

    /// Out of step isn't gone, and everyone who's in hears of it at once, not only the host.
    @Test func whoIsOutOfStepIsStillInTheJam() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            let on = AirState(song: Self.song("One"), playing: true, position: 0, jam: AirJam(id: "j1", with: ["owner", "Kim"]))
            _ = try await ola.send(.put, "social/air", on)
            /// What Kim is told next, and how long that took.
            func next(_ after: AirNow, _ act: () async throws -> Void) async throws -> AirNow {
                let began = ContinuousClock.now
                async let told = kim.get(AirNow.self, "social/air/Ola?after=\(after.version)")
                try await Task.sleep(for: .milliseconds(150))
                try await act()
                let now = try await told
                #expect(ContinuousClock.now - began < .seconds(5))
                return now
            }
            func desk() async throws -> JamDesk { try await ola.get(JamDesk.self, "social/air") }
            var now = try await kim.get(AirNow.self, "social/air/Ola")
            #expect(now.listeners == ["Kim"] && now.aside == [])
            now = try await next(now) { _ = try await owner.get(AirNow.self, "social/air/Ola") }
            #expect(now.listeners == ["Kim", "owner"] && now.aside == [])
            now = try await next(now) { _ = try await owner.status(.delete, "social/air/Ola?apart=1") }
            #expect(now.listeners == ["Kim"] && now.aside == ["owner"])
            let seen = try await desk()
            #expect(seen.aside == ["owner"] && seen.listeners == ["Kim"])
            // Looking whether it's still on keeps them there, and isn't news. Back in step is.
            _ = try await owner.get(AirNow.self, "social/air/Ola?apart=1")
            now = try await next(now) { _ = try await owner.get(AirNow.self, "social/air/Ola") }
            #expect(now.listeners == ["Kim", "owner"] && now.aside == [])
            // From an app that doesn't say which it is, they've gone until it looks.
            now = try await next(now) { _ = try await owner.status(.delete, "social/air/Ola") }
            #expect(now.listeners == ["Kim"] && now.aside == [])
            now = try await next(now) { _ = try await owner.get(AirNow.self, "social/air/Ola?apart=1") }
            #expect(now.aside == ["owner"])
            now = try await next(now) { _ = try await owner.status(.delete, "social/air/Ola") }
            #expect(now.aside == [] && now.listeners == ["Kim"])
            // Closed without a word.
            _ = try await owner.get(AirNow.self, "social/air/Ola?apart=1")
            w.clock.advance(61)
            _ = try await ola.send(.put, "social/air", on)
            let left = try await desk()
            #expect(left.aside == [] && left.listeners == [])
            // Without a jam there's nothing to be in.
            _ = try await ola.send(.put, "social/air", AirState(song: Self.song("One"), playing: true, position: 0))
            _ = try await owner.get(AirNow.self, "social/air/Ola?apart=1")
            #expect(try await kim.get(AirNow.self, "social/air/Ola").aside == nil)
        }
    }

    /// The bytes of a song the server hasn't got.
    static func file(_ title: String, _ w: World) throws -> Data {
        let url = w.root.appending(path: "phone/\(title).flac")
        try SocialTests.song(url, title, artist: "Band", album: "Hers alone")
        return try Data(contentsOf: url)
    }

    @Test func whatYouSendCanBePlayed() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, making async throws in
            func on(_ phone: Phone, gifts: Bool = true) async throws { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, gifts: gifts)) }
            for phone in [owner, ola] { try await on(phone) }
            try await on(kim, gifts: false)
            let songs = [Self.song("One"), Self.song("Secret"), Self.song("New"), Self.song("Newer")]
            let body = ParcelRequest(to: "owner", title: "Hers", artist: "Band", album: true, note: "Loud", songs: songs)
            #expect(try await ola.status(.post, "social/parcels", ParcelRequest(to: "Kim", title: "Hers", album: true, songs: songs)) == .notFound)
            let sent = try JoinTests.decode(ParcelSent.self, try await ola.send(.post, "social/parcels", body))
            // One he has; one is hers on the server, and he gets it; two are only on her phone.
            #expect(sent.tickets.map { $0 != nil } == [false, false, true, true])
            let path = "social/parcels/\(sent.id)"
            var got = try await owner.get(Parcel.self, path)
            #expect(got.songs.map { $0.track != nil } == [true, true, false, false] && got.coming == 2 && got.count == 4 && got.note == "Loud")
            #expect(got.songs.map(\.coming) == [nil, nil, true, true])
            #expect(try await owner.get(SocialNews.self, "social/news").waiting == 1)
            #expect(try await kim.status(.get, path) == .notFound)
            let secret = try #require(got.songs[1].track?.id)
            #expect(try await owner.status(.get, "catalog/tracks/\(secret)") == .ok)
            #expect(try await kim.status(.get, "catalog/tracks/\(secret)") == .notFound)
            // It's to play, not in his albums, and nothing of his to delete.
            #expect(try await owner.albums().map(\.title) == ["Shared"])

            func put(_ phone: Phone, _ ticket: String, _ data: Data, _ name: String = "New.flac") async throws -> HTTPResponse.Status {
                try await phone.client.execute(uri: "/v1/social/lend/\(ticket)?name=\(name)", method: .put, headers: JoinTests.bearer(phone.token), body: ByteBuffer(data: data)).status
            }
            let ticket = try #require(sent.tickets[2]), other = try #require(sent.tickets[3]), new = try Self.file("New", w)
            #expect(try await put(kim, ticket, new) == .notFound)
            #expect(try await put(ola, ticket, Data("not music".utf8)) == .unprocessableContent)
            #expect(try await put(ola, ticket, new, "New.sh") == .badRequest)
            #expect(try await put(ola, ticket, new, "..%2F..%2FNew.flac") == .noContent)
            #expect(try await put(ola, ticket, new) == .notFound)
            got = try await owner.get(Parcel.self, path)
            #expect(got.songs.map { $0.track != nil } == [true, true, true, false] && got.coming == 1)
            #expect(try await owner.send(.get, "catalog/tracks/\(try #require(got.songs[2].track?.id))").body == ByteBuffer(data: new))
            #expect(FileManager.default.fileExists(atPath: w.config.lent.appending(path: Catalog.lentName("owner")).path))
            #expect(try await ola.status(.delete, "social/lend/\(other)") == .noContent)
            #expect(try await owner.get(Parcel.self, path).coming == 0)

            // Not opened, it's all still there after any time.
            let folder = w.config.lent.appending(path: Catalog.lentName("owner"))
            func age(_ days: Double) throws {
                for loan in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: w.clock.now - days * 86400)], ofItemAtPath: loan.path)
                }
            }
            func left() throws -> Int { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).count }
            // Played by the test's clock, which is ahead of the disk's.
            let sooner = Lending(config: w.config, social: w.social, catalog: w.catalog)
            try age(300)
            for (name, songs) in await making.together.waitingSongs() { await making.lending.keep(songs, for: name) }
            await sooner.tidy()
            #expect(try left() == 2)

            // Opened, it isn't waiting any more; it stays until one of them throws it away.
            #expect(try await owner.status(.post, path + "/open") == .noContent)
            #expect(try await owner.get(SocialNews.self, "social/news").waiting == 0)
            #expect(try await owner.get(MeMusicCore.Together.self, "social/together").parcels?.first?.opened != nil)

            // Played, it stays; a month after that, it goes.
            try age(29)
            await making.tidy()
            #expect(try left() == 2)
            try age(31)
            await making.tidy()
            #expect(try left() == 0)
            #expect(try await ola.status(.delete, path) == .noContent)
            #expect(try await owner.status(.get, path) == .notFound)
        }
    }

    /// In pieces, in any order. A connection that breaks costs one of them.
    @Test func aSongComesInPieces() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, gifts: true)) }
            let file = w.root.appending(path: "New.wav")
            try PlayNowTests.noise(file, seconds: 20, seed: 5)
            let whole = try Data(contentsOf: file), size = 1 << 20, starts = Array(stride(from: 0, to: whole.count, by: size))
            #expect(starts.count >= 3)
            let answer = try JoinTests.decode(LendAnswer.self, try await ola.send(.post, "social/lend", LendRequest(to: ["owner"], songs: [Self.song("New")])))
            let ticket = try #require(answer.tickets[0]), incoming = w.config.lent.appending(path: ".incoming")
            func put(_ phone: Phone, _ at: Int, _ data: Data, v: String = "a-1") async throws -> TestResponse {
                try await phone.client.execute(uri: "/v1/social/lend/\(ticket)/parts?name=New.wav&v=\(v)&at=\(at)&of=\(whole.count)", method: .put,
                                               headers: JoinTests.bearer(phone.token), body: ByteBuffer(data: data))
            }
            func piece(_ at: Int) -> Data { whole[at ..< min(at + size, whole.count)] }
            func there(_ v: String = "a-1") async throws -> [Int] { try await ola.get(LendParts.self, "social/lend/\(ticket)/parts?v=\(v)").have.map { Int($0.at) } }

            #expect(try await put(kim, 0, piece(0)).status == .notFound)
            #expect(try await kim.status(.get, "social/lend/\(ticket)/parts?v=a-1") == .notFound)
            // Nowhere but in its own folder, and nothing that isn't a piece of it.
            for v in ["", "..%2F..%2Fx", "a.b"] { #expect(try await put(ola, 0, piece(0), v: v).status == .badRequest) }
            #expect(try await put(ola, whole.count, Data([1])).status == .badRequest)
            #expect(try await put(ola, 0, Data([1])).status == .badRequest)
            #expect(try await there().isEmpty)

            // The last one first, one of them twice.
            for at in starts.dropFirst().reversed() + [starts[1]] {
                let said = try await put(ola, at, piece(at))
                #expect(said.status == .noContent && said.headers[HTTPField.Name(LendParts.done)!] == nil)
            }
            #expect(try await there() == Array(starts.dropFirst()))
            #expect(try await owner.get([FoundSong].self, "social/songs?q=New").isEmpty)
            // Another file by now: what was here of the old one is of no use.
            _ = try await put(ola, 0, piece(0), v: "b-2")
            #expect(try await there().isEmpty)
            #expect(try await there("b-2") == [0])
            for at in starts.dropFirst() { _ = try await put(ola, at, piece(at), v: "b-2") }
            #expect(try await ola.status(.get, "social/lend/\(ticket)/parts?v=b-2") == .notFound)
            let track = try #require(try await owner.get([FoundSong].self, "social/songs?q=New").first?.track)
            #expect(try await owner.send(.get, "catalog/tracks/\(track.id)").body == ByteBuffer(data: whole))
            #expect(try FileManager.default.contentsOfDirectory(atPath: incoming.path).isEmpty)
        }
    }

    /// The same playlist to two friends: the phone sends each song once.
    @Test func aSongIsSentOnce() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola, kim] { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, gifts: true)) }
            func pack(_ name: String, _ songs: [String]) async throws -> ParcelSent {
                try JoinTests.decode(ParcelSent.self, try await ola.send(.post, "social/parcels", ParcelRequest(to: name, title: "Mix", album: false, songs: songs.map(Self.song))))
            }
            let first = try await pack("owner", ["New", "Newer"]), second = try await pack("Kim", ["New", "Newer"])
            let one = try #require(first.tickets[0]), two = try #require(second.tickets[0]), new = try Self.file("New", w)
            #expect(one != two)
            let said = try await ola.client.execute(uri: "/v1/social/lend/\(one)?name=New.flac", method: .put, headers: JoinTests.bearer(ola.token), body: ByteBuffer(data: new))
            #expect(said.status == .noContent && said.headers[HTTPField.Name(LendParts.done)!] == "\(one),\(two)")
            for (phone, sent) in [(owner, first), (kim, second)] {
                let got = try await phone.get(Parcel.self, "social/parcels/\(sent.id)")
                #expect(got.songs.map { $0.track != nil } == [true, false] && got.coming == 1)
                #expect(try await phone.send(.get, "catalog/tracks/\(try #require(got.songs[0].track?.id))").body == ByteBuffer(data: new))
            }
            // Sent again later, it's here already.
            try FileManager.default.removeItem(at: w.config.lent.appending(path: Catalog.lentName("Kim")))
            #expect(try await pack("Kim", ["New", "Newer"]).tickets.map { $0 != nil } == [false, true])
            // For her whose phone it came from. Kim's would have to send her own.
            let other = try #require(first.tickets[1])
            #expect(try await ola.client.execute(uri: "/v1/social/lend/\(other)?name=Newer.flac", method: .put, headers: JoinTests.bearer(ola.token), body: ByteBuffer(data: try Self.file("Newer", w))).status == .noContent)
            try FileManager.default.removeItem(at: w.config.lent.appending(path: Catalog.lentName("Kim")))
            let kims = try JoinTests.decode(LendAnswer.self, try await kim.send(.post, "social/lend", LendRequest(to: ["Ola"], songs: [Self.song("Newer")])))
            #expect(kims.tickets[0] != nil)
        }
    }

    @Test func songsGoToWhoeverYouHearThemWith() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, making async throws in
            for phone in [owner, ola, kim] { try await phone.share() }
            let wanted = LendRequest(to: ["owner"], songs: [Self.song("Secret"), Self.song("New")])
            // Neither takes songs, and they're in nothing together.
            #expect(try await ola.status(.post, "social/lend", wanted) == .notFound)
            _ = try await ola.send(.put, "social/air", AirState(song: Self.song("Secret"), playing: true, position: 0, jam: AirJam(id: "j1", with: ["owner"])))
            let before = try await owner.get(AirNow.self, "social/air/Ola")
            #expect(before.song?.track == nil)
            async let next = owner.get(AirNow.self, "social/air/Ola?after=\(before.version)")
            try await Task.sleep(for: .milliseconds(120))
            let answer = try JoinTests.decode(LendAnswer.self, try await ola.send(.post, "social/lend", wanted))
            #expect(answer.tickets.map { $0 != nil } == [false, true])
            // His phone hears at once that it can play it.
            #expect(try await next.song?.track != nil)
            // Asked again before it came, it's the same ticket.
            #expect(try JoinTests.decode(LendAnswer.self, try await ola.send(.post, "social/lend", wanted)) == answer)
            #expect(try await kim.status(.post, "social/lend", wanted) == .notFound)

            // In a playlist together, too. And whoever leaves Friends has nothing lent any more.
            _ = try await ola.send(.post, "social/playlists", SharedPlaylistRequest(name: "Ours", members: ["Kim"], songs: [Self.song("Secret")]))
            #expect(try JoinTests.decode(LendAnswer.self, try await ola.send(.post, "social/lend", LendRequest(to: ["Kim"], songs: [Self.song("Secret")]))).tickets == [nil])
            let folder = w.config.lent.appending(path: Catalog.lentName("Kim"))
            #expect(FileManager.default.fileExists(atPath: folder.path))
            _ = try await kim.send(.put, "social/settings", SocialSettings(on: false))
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test func newsComesAtOnce() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            for phone in [owner, ola] {
                try await phone.share()
                #expect(try await phone.status(.put, "social/settings", SocialSettings(on: true, activity: false, music: false, requests: false, gifts: true)) == .ok)
            }
            func news(_ phone: Phone, after: SocialNews? = nil) async throws -> SocialNews {
                try await phone.get(SocialNews.self, "social/news" + (after.map { "?after=\($0.version)" } ?? ""))
            }
            let quiet = try await news(ola)
            #expect(quiet.waiting == 0)
            async let first = news(ola, after: quiet)
            try await Task.sleep(for: .milliseconds(120))
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("One"))) == .noContent)
            let sent = try await first
            #expect(sent.version != quiet.version && sent.waiting == 1)
            // One for later isn't news, and neither is it to whoever sent it.
            #expect(try await owner.status(.post, "social/gifts", GiftRequest(to: "Ola", song: Self.song("One"), opens: w.clock.now + 86400)) == .noContent)
            #expect(try await news(ola) == sent)
            #expect(try await news(owner).waiting == 0)

            // A jam is, to those who can join: once, however often she says it's still on.
            async let started = news(owner, after: news(owner))
            try await Task.sleep(for: .milliseconds(120))
            let on = AirState(song: Self.song("One"), playing: true, position: 0, jam: AirJam(id: "j1"))
            #expect(try await ola.status(.put, "social/air", on) == .ok)
            let rung = try await started
            #expect(try await ola.status(.put, "social/air", on) == .ok)
            #expect(try await news(owner) == rung)
            #expect(try await news(kim).waiting == 0)
        }
    }

    @Test func whatTwoTastesHaveInCommon() async throws {
        let w = try await Self.world()
        try await Self.phones(w) { owner, ola, kim, _ async throws in
            func on(_ phone: Phone, taste: Bool = true) async throws { _ = try await phone.send(.put, "social/settings", SocialSettings(on: true, taste: taste)) }
            func play(_ title: String, _ n: Int, _ artist: String = "Band") -> TastePlay { TastePlay(song: SongName(title: title, artist: artist, seconds: 200), plays: n) }
            try await on(owner)
            try await on(ola, taste: false)
            #expect(try await ola.status(.put, "social/taste", [play("Two", 9)]) == .noContent) // dropped
            #expect(try await owner.status(.get, "social/blend/Ola") == .notFound)
            try await on(ola)
            #expect(try await owner.get(Blend.self, "social/blend/Ola") == Blend(percent: 0, artists: [], songs: [], blind: []))
            #expect(try await owner.status(.put, "social/taste", [play("One", 10), play("Two", 3), play("Else", 5, "Others")]) == .noContent)
            #expect(try await ola.status(.put, "social/taste", [play("One", 4), play("Three", 8), play("Secret", 7)]) == .noContent)
            let blend = try await owner.get(Blend.self, "social/blend/Ola")
            #expect(blend.percent > 80 && blend.percent < 100 && blend.artists == ["Band"])
            #expect(Set(blend.songs.map(\.song.title)) == ["One", "Two", "Three"])
            #expect(blend.songs.first { $0.song.title == "One" }?.by == nil && blend.songs.first { $0.song.title == "Three" }?.by == "Ola")
            #expect(blend.blind.map(\.title) == ["Three", "Secret"])
            #expect(try await owner.get(Blend.self, "social/blend/Ola") == blend)
            // Off: gone, from the disk too.
            try await on(ola, taste: false)
            #expect(try await owner.status(.get, "social/blend/Ola") == .notFound)
            #expect(try !String(contentsOf: w.config.data.appending(path: "taste.json"), encoding: .utf8).contains("Three"))
        }
    }

    /// A phone from before any of this saves its settings, and hears back.
    @Test func olderPhones() async throws {
        let old = Data(#"{"on":true,"activity":true,"music":false,"requests":false,"paused":false,"hidden":[]}"#.utf8)
        #expect(try JSONDecoder().decode(SocialSettings.self, from: old) == SocialSettings(on: true, activity: true))
    }
}

private extension SocialTests.Phone {
    /// A POST or PUT that answers with something.
    func get<T: Decodable>(_: T.Type, _ path: String, or body: PlayableRequest) async throws -> T { try JoinTests.decode(T.self, try await send(.post, "social/playable", body)) }
    func get<T: Decodable>(_: T.Type, _ path: String, put body: AirState) async throws -> T { try JoinTests.decode(T.self, try await send(.put, path, body)) }
}
