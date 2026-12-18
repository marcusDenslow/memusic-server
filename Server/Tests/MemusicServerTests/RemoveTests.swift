import Foundation
@testable import MemusicServer
import MeMusicCore
import Testing

/// Deleting from a phone: only what's yours, what a playlist would lose stays (in Songs), and it all comes back.
@Suite struct RemoveTests {
    @Test func anAlbumGoesButWhatAPlaylistHasStays() async throws {
        guard FFmpeg.available else { return } // the songs' facts come from ffprobe
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "remove-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.path])
        try config.prepare()
        let album = config.library.appending(path: "Band/Record")
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        try PlayNowTests.noise(album.appending(path: "Keep Me.wav"), seconds: 1, seed: 7)
        try PlayNowTests.noise(album.appending(path: "Bye.wav"), seconds: 1, seed: 8)
        try Data([0xFF, 0xD8]).write(to: album.appending(path: "cover.jpg"))

        let auth = try Auth(config: config)
        let pipeline = Pipeline(config: config, auth: auth, sources: [])
        let importer = Importer(config: config, auth: auth, searches: Searches(sources: []), pipeline: pipeline)
        let owner = await auth.owner
        _ = await importer.add(ImportRequest(playlist: "Mix", quality: .efficient, tracks: [
            ImportTrack(title: "Keep Me", artist: "Band", album: nil, seconds: nil, isrc: nil),
        ]), user: owner)

        let catalog = Catalog(config: config)
        let mine = Catalog.Viewer(streams: owner), friend = Catalog.Viewer(own: "friend", streams: "friend")
        let entry = try #require(await catalog.list(for: mine).first)
        #expect(entry.removable == true)
        // The library is the owner's to delete, not a friend's.
        #expect(await catalog.list(for: friend).first?.removable == false)
        await #expect(throws: Catalog.RemoveError.self) { try await catalog.doomed(album: entry.id, for: friend) }

        let doomed = try await catalog.doomed(album: entry.id, for: mine)
        #expect(doomed.tracks.count == 2)
        let losses = await catalog.losses(of: Set(doomed.tracks.map(\.id)), lists: [(mine, await importer.playlists(for: owner))])
        let kept = try #require(doomed.tracks.first { $0.file == "Keep Me.wav" })
        #expect(losses == [kept.id: ["Mix"]])

        let trash = Trash(config: config)
        let gone = doomed.tracks.filter { $0.id != kept.id }.compactMap { doomed.paths[$0.id] }
        let id = try await trash.throwAway(title: doomed.title, user: owner, files: gone,
                                           keep: [doomed.paths[kept.id]!: doomed.roots[kept.id]!], folder: doomed.folder,
                                           roots: Set(doomed.roots.values))
        // The playlist's song is in Songs; the album's folder (and its artist's, left empty) went.
        let songs = config.library.appending(path: "Songs/Keep Me.wav")
        #expect(fm.fileExists(atPath: songs.path))
        #expect(!fm.fileExists(atPath: album.path))
        #expect(!fm.fileExists(atPath: config.library.appending(path: "Band").path))
        #expect(fm.fileExists(atPath: config.library.path))
        await catalog.invalidate()
        #expect(await catalog.list(for: mine).map(\.title) == ["Songs"])

        // Undo: everything where it was.
        #expect(await trash.restore(id, user: "someone else") == nil)
        #expect(await trash.restore(id, user: owner) != nil)
        #expect(fm.fileExists(atPath: album.appending(path: "Keep Me.wav").path))
        #expect(fm.fileExists(atPath: album.appending(path: "Bye.wav").path))
        #expect(fm.fileExists(atPath: album.appending(path: "cover.jpg").path))
        #expect(!fm.fileExists(atPath: songs.path))
    }

    /// A second copy of an album never goes into the first one's folder.
    @Test func twoCopiesNeverShareAFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "own-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let album = root.appending(path: "Woodkid - The Golden Age")
        #expect(Pipeline.ownFolder(album) == album)
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        try Data([0xFF, 0xD8]).write(to: album.appending(path: "cover.jpg"))
        #expect(Pipeline.ownFolder(album) == album) // a cover alone isn't a copy
        try Data().write(to: album.appending(path: "01 - The Golden Age.flac"))
        #expect(Pipeline.ownFolder(album).lastPathComponent == "Woodkid - The Golden Age (2)")
    }

    @Test func theServersOwnFoldersAreNeverDeleted() async throws {
        guard FFmpeg.available else { return }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "remove-own-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let own = root.appending(path: "My Music/Artist - Album")
        try fm.createDirectory(at: own, withIntermediateDirectories: true)
        try PlayNowTests.noise(own.appending(path: "Song.wav"), seconds: 1, seed: 9)
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": root.appending(path: "data").path,
                                                   "MEMUSIC_LIBRARY_PATHS": root.appending(path: "My Music").path])
        try config.prepare()
        let catalog = Catalog(config: config)
        let entry = try #require(await catalog.list(for: Catalog.Viewer(streams: "owner")).first)
        #expect(entry.removable == false)
        await #expect(throws: Catalog.RemoveError.self) { try await catalog.doomed(album: entry.id, for: Catalog.Viewer(streams: "owner")) }
    }
}
