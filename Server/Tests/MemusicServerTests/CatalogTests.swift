import Foundation
@testable import MemusicServer
import MeMusicCore
import Testing

/// Whose music the catalogue shows: the library to everyone, a user's own folder (music/users/<name>) and what they
/// played from search without keeping it (music/stream/<name>) only to them, and something just filed straight away
/// rather than when the index next gets old.
@Suite struct CatalogTests {
    @Test func eachPersonSeesTheLibraryAndTheirOwn() async throws {
        guard FFmpeg.available else { return } // the songs' facts come from ffprobe
        let root = FileManager.default.temporaryDirectory.appending(path: "catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path])
        try config.prepare()
        let shared = config.library.appending(path: "Owner - Shared")
        let friends = config.music.appending(path: "users/friend/Songs")
        let streamed = config.music.appending(path: "stream/friend/j123")
        for dir in [shared, friends, streamed] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try PlayNowTests.noise(shared.appending(path: "01 - Shared.wav"), seconds: 1, seed: 1)
        try PlayNowTests.noise(friends.appending(path: "Mine.wav"), seconds: 1, seed: 2)
        let once = streamed.appending(path: "Once.wav")
        try PlayNowTests.noise(once, seconds: 1, seed: 4)
        // Played from search a moment ago, not kept: on the shelf, going in a week.
        let shelf = Shelf(file: root.appending(path: "shelf.json"))
        await shelf.add(track: "t-once", file: once, album: "a-once", folder: nil, user: "friend", keep: false)

        let catalog = Catalog(config: config, shelf: shelf)
        let library = await catalog.list()
        let theirs = await catalog.list(for: Catalog.Viewer(own: "friend", streams: "friend"))
        let others = await catalog.list(for: Catalog.Viewer(own: "someone else", streams: "someone else"))
        #expect(library.count == 1)
        #expect(theirs.count == 3)
        #expect(others.count == 1)
        // Their Songs folder and the one song played from search are songs, not albums; that one says when it goes.
        let loose = theirs.filter { $0.loose == true }
        #expect(loose.count == 2)
        let going = try #require(theirs.first { $0.expires != nil })
        #expect(abs(going.expires! - Date().addingTimeInterval(7 * 86400).timeIntervalSince1970) < 120)
        #expect(library.allSatisfy { $0.loose != true && $0.expires == nil })

        // Filed a moment ago: there once the catalogue is told, without waiting ten minutes.
        let added = config.library.appending(path: "Owner - New")
        try FileManager.default.createDirectory(at: added, withIntermediateDirectories: true)
        try PlayNowTests.noise(added.appending(path: "01 - New.wav"), seconds: 1, seed: 3)
        #expect(await catalog.list().count == 1)
        await catalog.invalidate()
        #expect(await catalog.list().count == 2)
    }

    @Test func anImportIsAPlaylistOfWhatTheServerHas() async throws {
        guard FFmpeg.available else { return }
        let root = FileManager.default.temporaryDirectory.appending(path: "playlists-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path])
        try config.prepare()
        let folder = config.library.appending(path: "Songs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try PlayNowTests.noise(folder.appending(path: "Alison.wav"), seconds: 1, seed: 5)
        try PlayNowTests.noise(folder.appending(path: "Rutti.wav"), seconds: 1, seed: 6)

        let auth = try Auth(config: config)
        let pipeline = Pipeline(config: config, auth: auth, sources: [])
        let importer = Importer(config: config, auth: auth, searches: Searches(sources: []), pipeline: pipeline)
        let owner = await auth.owner
        _ = await importer.add(ImportRequest(playlist: "Shoegaze", quality: .efficient, tracks: [
            ImportTrack(title: "Rutti", artist: "Slowdive", album: nil, seconds: nil, isrc: nil),
            ImportTrack(title: "Not Here", artist: "Nobody", album: nil, seconds: nil, isrc: nil),
            ImportTrack(title: "Alison (Remastered)", artist: "Slowdive", album: nil, seconds: nil, isrc: nil),
        ]), user: owner)

        let catalog = Catalog(config: config)
        let lists = await catalog.playlists(await importer.playlists(for: owner), user: owner, for: Catalog.Viewer(streams: owner))
        let shoegaze = try #require(lists.first)
        #expect(lists.count == 1)
        #expect(shoegaze.album.playlist == true)
        #expect(shoegaze.album.title == "Shoegaze")
        // The two it has, in the playlist's order (a remaster's title still finds the song); the one it hasn't, left out.
        #expect(shoegaze.tracks.map(\.file) == ["Rutti.wav", "Alison.wav"])
        // Somebody else's imports aren't theirs.
        #expect(await importer.playlists(for: "someone else").isEmpty)
    }
}
