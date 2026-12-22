import Foundation
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// How long music stays: for good unless the owner says otherwise; then what the server filed goes once it's old
/// enough, to the trash, never a playlist's songs and never the server's own music folders.
@Suite struct RetentionTests {
    struct Setup {
        let config: ServerConfig
        let auth: Auth
        let catalog: Catalog
        let importer: Importer
        let trash: Trash
        let retention: Retention
        let root: URL
        let mine: URL
    }

    static let day: TimeInterval = 86400

    /// A song file, dated `daysAgo`.
    static func song(_ url: URL, daysAgo: Double, seed: UInt64) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PlayNowTests.noise(url, seconds: 1, seed: seed)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -daysAgo * day)], ofItemAtPath: url.path)
    }

    /// The library: an old album ("Band/Record", one of its songs in a playlist), an old loose song and a new one; Ola's
    /// own folder with an old album; and the owner's own music folder (MEMUSIC_LIBRARY_PATHS) with an old album.
    static func setup() async throws -> Setup {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "retention-\(UUID().uuidString)")
        let mine = root.appending(path: "my-music")
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.appending(path: "data").path,
                                                   "MEMUSIC_MUSIC": root.appending(path: "music").path,
                                                   "MEMUSIC_LIBRARY_PATHS": mine.path])
        try config.prepare()
        try song(config.library.appending(path: "Band/Record/Keep Me.wav"), daysAgo: 200, seed: 1)
        try song(config.library.appending(path: "Band/Record/Bye.wav"), daysAgo: 200, seed: 2)
        try song(config.library.appending(path: "Songs/Old One.wav"), daysAgo: 120, seed: 3)
        try song(config.library.appending(path: "Songs/New One.wav"), daysAgo: 2, seed: 4)
        try song(config.music.appending(path: "users/Ola/Someone - Theirs/Track.wav"), daysAgo: 90, seed: 5)
        try song(mine.appending(path: "Mine - Forever/Song.wav"), daysAgo: 900, seed: 6)

        let auth = try Auth(config: config)
        _ = try await auth.newCode(urls: [], user: "Ola", priority: nil, days: 7)
        let pipeline = Pipeline(config: config, auth: auth, sources: [])
        let importer = Importer(config: config, auth: auth, searches: Searches(sources: []), pipeline: pipeline)
        _ = await importer.add(ImportRequest(playlist: "Mix", quality: .efficient, tracks: [
            ImportTrack(title: "Keep Me", artist: "Band", album: nil, seconds: nil, isrc: nil),
        ]), user: await auth.owner)
        let catalog = Catalog(config: config)
        let trash = Trash(config: config)
        return Setup(config: config, auth: auth, catalog: catalog, importer: importer, trash: trash,
                     retention: Retention(config: config, auth: auth, catalog: catalog, importer: importer, trash: trash),
                     root: root, mine: mine)
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func keptForGoodUnlessSaid() async throws {
        guard FFmpeg.available else { return } // the songs' facts come from ffprobe
        let s = try await Self.setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        #expect(await s.retention.days == nil)
        #expect(await s.retention.setting() == RetentionSetting(days: nil))
        await s.retention.sweep()
        #expect(Self.exists(s.config.library.appending(path: "Band/Record/Bye.wav")))
        #expect(Self.exists(s.config.library.appending(path: "Songs/Old One.wav")))
    }

    @Test func oldMusicGoesToTheTrash() async throws {
        guard FFmpeg.available else { return }
        let s = try await Self.setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let lib = s.config.library

        // What 100 days would take: the album (less the playlist's song), Ola's album, the 120-day-old song.
        let preview = await s.retention.setting(asking: 100)
        #expect(preview.days == nil)
        #expect(preview.albums == 1)
        #expect(preview.songs == 1)
        let at60 = await s.retention.setting(asking: 60)
        #expect(at60.albums == 2)

        let set = await s.retention.set(60)
        #expect(set.days == 60)
        #expect(set.albums == 0 && set.songs == 0) // nothing left to take
        #expect(!Self.exists(lib.appending(path: "Band/Record/Bye.wav")))
        #expect(Self.exists(lib.appending(path: "Band/Record/Keep Me.wav"))) // the playlist needs it
        #expect(!Self.exists(lib.appending(path: "Songs/Old One.wav")))
        #expect(Self.exists(lib.appending(path: "Songs/New One.wav")))
        #expect(!Self.exists(s.config.music.appending(path: "users/Ola/Someone - Theirs")))
        // The owner's own music folder is never touched, however old.
        #expect(Self.exists(s.mine.appending(path: "Mine - Forever/Song.wav")))

        // Kept, over a restart.
        let again = Retention(config: s.config, auth: s.auth, catalog: s.catalog, importer: s.importer, trash: s.trash)
        #expect(await again.days == 60)
        _ = await again.set(nil)
        #expect(await Retention(config: s.config, auth: s.auth, catalog: s.catalog, importer: s.importer, trash: s.trash).days == nil)
    }

    @Test func onlyTheOwnerSetsIt() async throws {
        let s = try JoinTests.server()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let friend = try await OwnerTests.invited(s, "Ola")
        let mine = try await OwnerTests.ownerPhone(s)
        let pipeline = Pipeline(config: s.config, auth: s.auth, sources: [])
        let searches = Searches(sources: [])
        let importer = Importer(config: s.config, auth: s.auth, searches: searches, pipeline: pipeline)
        let catalog = Catalog(config: s.config), trash = Trash(config: s.config)
        let router = MemusicServer.routes(
            config: s.config, auth: s.auth, sources: [], searches: searches, pipeline: pipeline, importer: importer,
            upgrader: Upgrader(config: s.config, auth: s.auth, searches: searches, pipeline: pipeline), catalog: catalog,
            backups: Backups(config: s.config), trash: trash, joins: s.joins,
            retention: Retention(config: s.config, auth: s.auth, catalog: catalog, importer: importer, trash: trash))
        try await Application(router: router).test(.router) { client async throws in
            #expect(try await client.execute(uri: "/v1/owner/retention", method: .get, headers: JoinTests.bearer(friend)).status == .forbidden)
            #expect(try await client.execute(uri: "/v1/owner/retention", method: .put, headers: JoinTests.bearer(friend),
                                             body: JoinTests.json(["days": 30])).status == .forbidden)
            #expect(try await client.decode(RetentionSetting.self, uri: "/v1/owner/retention", method: .get, headers: JoinTests.bearer(mine))
                == RetentionSetting(days: nil))
            #expect(try await client.execute(uri: "/v1/owner/retention?days=2", method: .get, headers: JoinTests.bearer(mine)).status == .badRequest)
            let set = try JoinTests.decode(RetentionSetting.self, try await client.execute(uri: "/v1/owner/retention", method: .put,
                                                                                           headers: JoinTests.bearer(mine), body: JoinTests.json(["days": 90])))
            #expect(set.days == 90)
            let off = try await client.execute(uri: "/v1/owner/retention", method: .put, headers: JoinTests.bearer(mine),
                                               body: ByteBuffer(string: #"{"days":null}"#))
            #expect(try JoinTests.decode(RetentionSetting.self, off).days == nil)
        }
    }
}
