import Foundation
import MeMusicCore

/// The server's collection, to play on the phone without keeping it there (`GET /v1/catalog`…): one entry per folder.
///
/// Everyone sees the library (MEMUSIC_LIBRARY_PATHS and music/library, where the owner's music is filed). Each person
/// also sees what's only theirs, never anyone else's: someone who isn't the owner, their own folder (music/users/<name>,
/// their requests and the music they played from search and kept); and everyone, what they played from search without
/// keeping (music/stream/<name>), each with when the server lets it go. A folder of loose songs is marked as such, so
/// the phone can list them one by one.
actor Catalog {
    /// Whose own music joins the library: `own`, someone who isn't the owner (their music/users folder); `streams`,
    /// whoever is asking (their music/stream folder). Both nil for the server's command line: the library alone.
    struct Viewer: Sendable {
        var own: String?
        var streams: String?
        static let library = Viewer()
    }

    /// What a set of folders is, looked up by id.
    private struct Lookups {
        var albums: [CatalogAlbum] = []
        var tracks: [String: [CatalogTrack]] = [:]
        var files: [String: String] = [:]
        var covers: [String: String] = [:]
        /// Each album's folder, and the top folder it's under.
        var folders: [String: String] = [:]
        var roots: [String: String] = [:]
        var build: Date?
    }

    private let config: ServerConfig
    private let shelf: Shelf?
    private let index: LibrarySource
    private var shared = Lookups()
    /// The top folders (MEMUSIC_LIBRARY_PATHS and music/library), as paths.
    private let roots: Set<String>
    /// The other folders asked about (a user's own, a user's streams), by path: an index each, made the first time.
    private var folders: [String: (index: LibrarySource, lookups: Lookups)] = [:]

    init(config: ServerConfig, shelf: Shelf? = nil) {
        self.config = config
        self.shelf = shelf
        var roots = config.libraryPaths
        if !roots.contains(where: { $0.standardizedFileURL.path == config.library.standardizedFileURL.path }) {
            roots.append(config.library)
        }
        self.roots = Set(roots.map { $0.standardizedFileURL.path })
        index = LibrarySource(roots: roots, cache: config.data.appending(path: "catalog-index.json"))
    }

    // MARK: Asking

    func list(for viewer: Viewer = .library) async -> [CatalogAlbum] {
        await refresh()
        let extra = await others(viewer)
        let mine = marked(shared, viewer)
        guard !extra.isEmpty else { return mine }
        return (mine + extra.flatMap { marked($0, viewer) }).sorted { ($0.artist ?? "", $0.title) < ($1.artist ?? "", $1.title) }
    }

    func album(_ id: String, for viewer: Viewer = .library) async -> CatalogAlbumDetail? {
        await refresh()
        for l in [shared] + (await others(viewer)) {
            if let album = marked(l, viewer).first(where: { $0.id == id }) { return CatalogAlbumDetail(album: album, tracks: l.tracks[id] ?? []) }
        }
        return nil
    }

    /// The albums, each saying whether this viewer may delete it.
    private func marked(_ l: Lookups, _ viewer: Viewer) -> [CatalogAlbum] {
        l.albums.map { album in
            var album = album
            album.removable = refusal(l.roots[album.id] ?? "", viewer) == nil
            return album
        }
    }

    // MARK: Deleting

    enum RemoveError: Error {
        case notFound
        /// Not theirs to delete: why, in words.
        case refused(String)
    }

    /// What deleting would take: its songs (catalogue ids), each one's file and the top folder it's under, and the
    /// album's folder when a whole one goes.
    struct Doomed: Sendable {
        var title: String
        var tracks: [CatalogTrack] = []
        var paths: [String: String] = [:]
        var roots: [String: String] = [:]
        var folder: String?
    }

    /// Why this viewer may not delete from under `root`, or nil when they may. The library everyone shares (music/
    /// library): its owner only. The server's own music folders (MEMUSIC_LIBRARY_PATHS): no one, from a phone. A
    /// user's own folder and their streams are only ever theirs to see.
    private func refusal(_ root: String, _ viewer: Viewer) -> String? {
        if root == config.library.standardizedFileURL.path {
            return viewer.own == nil ? nil : "That's in the library everyone on this server shares: only its owner can delete it."
        }
        if roots.contains(root) || root.isEmpty {
            return "That's in one of the server's own music folders. meMusic doesn't delete from those: do it on the server itself."
        }
        return nil
    }

    /// A whole album (one entry, one folder).
    func doomed(album id: String, for viewer: Viewer) async throws -> Doomed {
        await refresh()
        for l in [shared] + (await others(viewer)) {
            guard let album = l.albums.first(where: { $0.id == id }) else { continue }
            let root = l.roots[id] ?? ""
            if let why = refusal(root, viewer) { throw RemoveError.refused(why) }
            var out = Doomed(title: album.title, folder: l.folders[id])
            for t in l.tracks[id] ?? [] {
                guard let path = l.files[t.id] else { continue }
                out.tracks.append(t)
                out.paths[t.id] = path
                out.roots[t.id] = root
            }
            return out
        }
        throw RemoveError.notFound
    }

    /// Songs, by catalogue id or by their file (`paths`, a song played from search found through the pipeline's
    /// shelf). Every song of one folder: that folder goes too.
    func doomed(tracks ids: [String], paths given: [String: String], for viewer: Viewer) async throws -> Doomed {
        await refresh()
        let all = [shared] + (await others(viewer))
        var byPath: [String: (l: Int, album: String, track: CatalogTrack)] = [:]
        for (i, l) in all.enumerated() {
            for (album, tracks) in l.tracks {
                for t in tracks { if let p = l.files[t.id] { byPath[Self.resolved(p)] = (i, album, t) } }
            }
        }
        var out = Doomed(title: "")
        var albums: [String: (l: Int, count: Int)] = [:]
        for id in ids {
            var path = given[id]
            if path == nil { for l in all where path == nil { path = l.files[id] } }
            guard let path, let hit = byPath[Self.resolved(path)], out.paths[hit.track.id] == nil else { continue }
            let l = all[hit.l], root = l.roots[hit.album] ?? ""
            if let why = refusal(root, viewer) { throw RemoveError.refused(why) }
            out.tracks.append(hit.track)
            out.paths[hit.track.id] = l.files[hit.track.id]
            out.roots[hit.track.id] = root
            albums[hit.album, default: (hit.l, 0)].count += 1
        }
        guard !out.tracks.isEmpty else { throw RemoveError.notFound }
        if albums.count == 1, case let (album, hit)? = albums.first, let whole = all[hit.l].tracks[album], whole.count == hit.count,
           let entry = all[hit.l].albums.first(where: { $0.id == album }) {
            out.folder = all[hit.l].folders[album]
            out.title = whole.count == 1 ? whole[0].title : entry.title
        } else {
            out.title = out.tracks.count == 1 ? out.tracks[0].title : "\(out.tracks.count) songs"
        }
        return out
    }

    /// Which of these songs a playlist would lose: one of its songs is this one, and nothing else the playlist's
    /// owner can see stands in for it. Song id → the playlists, for every person's playlists (`lists`: who, as a
    /// viewer, and theirs).
    func losses(of ids: Set<String>, lists: [(viewer: Viewer, wanted: [ServerPlaylists.Wanted])]) async -> [String: [String]] {
        await refresh()
        var out: [String: [String]] = [:]
        for (viewer, wanted) in lists where !wanted.isEmpty {
            let all = ([shared] + (await others(viewer))).flatMap { $0.tracks.values.flatMap { $0 } }
            guard all.contains(where: { ids.contains($0.id) }) else { continue }
            let before = ServerPlaylists.Finder(all), after = ServerPlaylists.Finder(all.filter { !ids.contains($0.id) })
            for list in wanted {
                for song in list.tracks {
                    guard let had = before.find(song), ids.contains(had.id), after.find(song) == nil else { continue }
                    if !(out[had.id] ?? []).contains(list.name) { out[had.id, default: []].append(list.name) }
                }
            }
        }
        return out
    }

    private static func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    func file(_ id: String, for viewer: Viewer = .library) async -> URL? {
        await refresh()
        if let path = shared.files[id] { return URL(fileURLWithPath: path) }
        for l in await others(viewer) {
            if let path = l.files[id] {
                // Played again: a song that isn't kept stays another week from now.
                await shelf?.touch(path: path)
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// A song's own picture, embedded in the file (FLAC read directly, anything else through ffmpeg). nil when it
    /// has none.
    func picture(_ id: String, for viewer: Viewer = .library) async -> Data? {
        await refresh()
        var path = shared.files[id]
        if path == nil { for l in await others(viewer) where path == nil { path = l.files[id] } }
        guard let path else { return nil }
        let url = URL(fileURLWithPath: path)
        if url.pathExtension.lowercased() == "flac" { return FLACReader.read(url, picture: true)?.picture }
        return FFmpeg.picture(url)
    }

    func cover(_ id: String, for viewer: Viewer = .library) async -> URL? {
        await refresh()
        if let path = shared.covers[id] { return URL(fileURLWithPath: path) }
        for l in await others(viewer) { if let path = l.covers[id] { return URL(fileURLWithPath: path) } }
        return nil
    }

    /// Playlists as this server has them: each one's songs found among everything this viewer can see (the library and
    /// their own), in the playlist's order; songs it hasn't got are left out. `user` names whose playlists they are.
    func playlists(_ wanted: [ServerPlaylists.Wanted], user: String, for viewer: Viewer) async -> [CatalogAlbumDetail] {
        await refresh()
        let all = ([shared] + (await others(viewer))).flatMap { $0.tracks.values.flatMap { $0 } }
        let finder = ServerPlaylists.Finder(all)
        return wanted.compactMap { list in
            var seen: Set<String> = []
            let tracks = list.tracks.compactMap(finder.find).filter { seen.insert($0.id).inserted }
            guard !tracks.isEmpty else { return nil }
            var album = CatalogAlbum(id: ServerPlaylists.id(user, list.name), title: list.name, songs: tracks.count,
                                     seconds: tracks.reduce(0) { $0 + $1.seconds }, bytes: tracks.reduce(0) { $0 + $1.bytes },
                                     format: Set(tracks.map(\.format.short)).count == 1 ? tracks.first?.format.short : nil, hasCover: false)
            album.playlist = true
            // Theirs: deleting it takes the list away, never its songs.
            album.removable = true
            return CatalogAlbumDetail(album: album, tracks: tracks)
        }
    }

    /// Something was just filed (a request delivered, a song played from search kept): look again at once rather
    /// than when the index next gets old, so it's there the next time the phone looks.
    func invalidate() async {
        await index.invalidate()
        shared.build = nil
        for path in folders.keys {
            await folders[path]?.index.invalidate()
            folders[path]?.lookups.build = nil
        }
    }

    // MARK: Building

    /// The index rescans itself when it's ten minutes old (or invalidated); the lookups are rebuilt from it at most
    /// once a minute.
    private func refresh() async {
        if let build = shared.build, build.timeIntervalSinceNow > -60 { return }
        shared = Self.lookups(await index.snapshot(), roots: roots)
    }

    /// The viewer's own folders, those that exist.
    private func others(_ viewer: Viewer) async -> [Lookups] {
        var out: [Lookups] = []
        if let own = viewer.own, let l = await lookups(config.music.appending(path: "users/\(fileSafe(own))"), streams: false) {
            out.append(l)
        }
        if let user = viewer.streams, let l = await lookups(config.music.appending(path: "stream/\(fileSafe(user))"), streams: true) {
            out.append(l)
        }
        return out
    }

    /// A folder outside the library: indexed the first time, then kept up the same way. `streams`: what was played
    /// from search and not kept, so each entry says when it goes.
    private func lookups(_ folder: URL, streams: Bool) async -> Lookups? {
        let key = folder.standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: key) else { return nil }
        if folders[key] == nil {
            let name = folder.pathComponents.suffix(2).map(fileSafe).joined(separator: "-")
            folders[key] = (LibrarySource(roots: [folder], cache: config.data.appending(path: "catalog-index-\(name).json")), Lookups())
        }
        guard let entry = folders[key] else { return nil }
        if let build = entry.lookups.build, build.timeIntervalSinceNow > -60 { return entry.lookups }
        var built = Self.lookups(await entry.index.snapshot(), roots: [key], singlesLoose: streams)
        if streams, let shelf {
            for i in built.albums.indices {
                let files = (built.tracks[built.albums[i].id] ?? []).compactMap { built.files[$0.id] }
                built.albums[i].expires = await shelf.expiry(of: files)
            }
        }
        folders[key]?.lookups = built
        return built
    }

    /// `singlesLoose`: a folder holding one song is that song, not an album (what was played from search: a song
    /// gets a folder of its own there).
    private static func lookups(_ folders: [LibrarySource.Album], roots: Set<String>, singlesLoose: Bool = false) -> Lookups {
        var l = Lookups()
        var known: [String: String] = [:]
        func resolved(_ path: String) -> String {
            if let hit = known[path] { return hit }
            let r = Self.resolved(path)
            known[path] = r
            return r
        }
        for folder in folders {
            let id = stableID("a", folder.folder)
            l.folders[id] = folder.folder
            // Compared with links followed: the index may name a folder differently (/private/var for /var on a Mac).
            let at = resolved(folder.folder)
            l.roots[id] = roots.filter { at == resolved($0) || at.hasPrefix(resolved($0) + "/") }.max { $0.count < $1.count }
            var (album, loose) = Self.album(for: folder, roots: roots)
            if singlesLoose, folder.tracks.count == 1 { loose = true }
            l.tracks[id] = album.tracks.map { t in
                let tid = stableID("t", t.path)
                l.files[tid] = t.path
                return CatalogTrack(id: tid, title: t.title, artist: t.artist ?? album.artist, number: t.number, seconds: t.seconds,
                                    bytes: t.bytes, format: t.format, file: URL(fileURLWithPath: t.path).lastPathComponent)
            }
            let image = Self.pickCover(album.images)
            l.covers[id] = image
            let formats = Set(album.tracks.map(\.format))
            let format = formats.count == 1 ? formats.first?.short : (album.tracks.allSatisfy(\.format.isLossless) ? "Lossless" : nil)
            var entry = CatalogAlbum(id: id, title: album.title, artist: album.artist, year: album.year, songs: album.tracks.count,
                                     seconds: album.tracks.reduce(0) { $0 + $1.seconds }, bytes: album.tracks.reduce(0) { $0 + $1.bytes },
                                     format: format, hasCover: image != nil)
            entry.loose = loose
            l.albums.append(entry)
        }
        l.albums.sort { ($0.artist ?? "", $0.title) < ($1.artist ?? "", $1.title) }
        l.build = .now
        return l
    }

    /// One entry per folder, as on disk. A real album folder (its songs agree on the album tag) keeps the name its
    /// tags give it. A folder of loose songs (Songs/, Singles/, anything mixed) is named after the folder, since no
    /// one album tag fits it, and marked loose. Songs straight in a top folder show as "Songs": in Docker that folder
    /// is a mount point whose own name means nothing.
    private static func album(for folder: LibrarySource.Album, roots: Set<String>) -> (LibrarySource.Album, Bool) {
        let tags = Set(folder.tracks.compactMap { $0.album?.lowercased() })
        let top = roots.contains(folder.folder)
        let named = URL(fileURLWithPath: folder.folder).lastPathComponent.lowercased()
        guard tags.count > 1 || (top && tags.isEmpty) || ["songs", "singles"].contains(named) else { return (folder, false) }
        var loose = folder
        loose.title = top ? "Songs" : URL(fileURLWithPath: folder.folder).lastPathComponent
        loose.artist = nil
        loose.year = nil
        return (loose, true)
    }

    /// cover.jpg, folder.png, front.jpg… else whatever image there is.
    static func pickCover(_ images: [String]) -> String? {
        let named = { (name: String) in images.first { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent.lowercased() == name } }
        return ["cover", "folder", "front", "album", "artwork"].lazy.compactMap(named).first ?? images.first
    }
}
