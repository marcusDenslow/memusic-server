import Foundation
import MeMusicCore

/// The server's collection, to play on the phone without keeping it there (`GET /v1/catalog`…): one entry per folder.
///
/// Everyone sees the library (MEMUSIC_LIBRARY_PATHS and music/library, where the owner's music is filed). Each person
/// also sees what's theirs: someone who isn't the owner, their own folder (music/users/<name>, their requests and the
/// music they played from search and kept); and everyone, what they played from search without keeping
/// (music/stream/<name>), each with when the server lets it go. Somebody else's folder only when they share their music
/// with the one asking (`Viewer.friends`), and what they played from search never. A folder of loose songs is marked as
/// such, so the phone can list them one by one.
actor Catalog {
    /// Whose music joins the library, for one person asking. Made in one place, `Social.viewer(for:)`, since it depends
    /// on what the others share.
    struct Viewer: Sendable {
        /// Someone who isn't the owner: their music/users folder.
        var own: String?
        /// Whoever is asking: their music/stream folder.
        var streams: String?
        /// The server's owner: whose music is in music/library.
        var owner: String?
        /// The others who share their music with them: those music/users folders too, to play but never to delete from.
        var friends: [String] = []
        /// Whose name they may see on an album: everyone who shares their music with them, and their own if they do.
        var named: Set<String> = []
        /// Whoever is asking: what friends have lent them (`Lending`).
        var lent: String?
        /// The owner lets everyone copy everything to their phones (`Keeping`).
        var keepsAll = false
        /// The library alone.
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
        /// Each album the server filed itself: when it came, and who for if that was written down (`Provenance`). Not
        /// loose songs, nor what was there already.
        var came: [String: (user: String?, at: Double)] = [:]
        /// Each song's album.
        var albumOf: [String: String] = [:]
        /// Each album's name, and each song's album by its own tag: among loose songs they aren't the same. For what's lent, the
        /// album whoever sent it has it on.
        var titles: [String: String] = [:]
        var tagged: [String: String] = [:]
        var finder = LazyFinder([])
        var build: Date?
        /// What friends have lent somebody: to play when it's named, and not in their lists.
        var lent = false
        /// Albums among somebody's streams that came out of someone else's folder.
        var borrowed: Set<String> = []
    }

    /// Finds songs by title, artist and length. Made the first time one is looked for and kept as long as the lookups
    /// are: every song's key takes a regular expression, too much to do for each play a friend sends.
    private final class LazyFinder {
        private let tracks: [CatalogTrack]
        private lazy var finder = ServerPlaylists.Finder(tracks)
        /// What was asked for and every copy of it here: a Friends page asks for the same songs every few seconds.
        private var known: [ImportTrack: [CatalogTrack]] = [:]
        init(_ tracks: [CatalogTrack]) { self.tracks = tracks }

        func all(_ wanted: ImportTrack) -> [CatalogTrack] {
            if let known = known[wanted] { return known }
            if known.count >= 50000 { known = [:] }
            let found = finder.all(wanted)
            known[wanted] = found
            return found
        }
    }

    private let config: ServerConfig
    private let shelf: Shelf?
    private let provenance: Provenance?
    private let index: LibrarySource
    private var shared = Lookups()
    /// The top folders (MEMUSIC_LIBRARY_PATHS and music/library), as paths.
    private let roots: Set<String>
    /// music/library, the one of them the server files into.
    private let library: String
    /// The other folders asked about (a user's own, a user's streams), by path: an index each, made the first time.
    private var folders: [String: (index: LibrarySource, lookups: Lookups)] = [:]

    init(config: ServerConfig, shelf: Shelf? = nil, provenance: Provenance? = nil) {
        self.config = config
        self.shelf = shelf
        self.provenance = provenance
        library = config.library.standardizedFileURL.path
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
        let extra = await others(viewer).filter { !$0.lent }
        let mine = marked(shared, viewer)
        guard !extra.isEmpty else { return mine }
        return (mine + extra.flatMap { marked($0, viewer) }).sorted { ($0.artist ?? "", $0.title) < ($1.artist ?? "", $1.title) }
    }

    func album(_ id: String, for viewer: Viewer = .library) async -> CatalogAlbumDetail? {
        await refresh()
        for l in [shared] + (await others(viewer)) {
            if let album = marked(l, viewer).first(where: { $0.id == id }) {
                return CatalogAlbumDetail(album: album, tracks: Self.marked(l.tracks[id] ?? [], keep: album.keep))
            }
        }
        return nil
    }

    /// The albums, each saying whether this viewer may delete it, and who brought it when they may know.
    private func marked(_ l: Lookups, _ viewer: Viewer) -> [CatalogAlbum] {
        // Both go by the top folder an album is under: worked out once for each of those, not for every album.
        var tops: [String: (removable: Bool, whose: String?)] = [:]
        let keeps = keeps(l, viewer)
        return l.albums.map { album in
            let root = l.roots[album.id] ?? ""
            let top = tops[root] ?? (refusal(root, viewer) == nil, whose(root, viewer))
            tops[root] = top
            var album = album
            album.removable = top.removable
            album.keep = keeps(album.id)
            if let came = l.came[album.id], let user = came.user ?? top.whose, viewer.named.contains(user) {
                album.brought = AlbumCredit(user: user, at: came.at, you: user == viewer.own ?? viewer.owner)
            }
            return album
        }
    }

    /// Which of these albums are this viewer's to copy to their phone (`KeepRule`): their own, and for the owner everything in
    /// the library and the server's own music folders. Not what somebody else shares, nor what was only played out of
    /// another's folder. Everything, when the owner lets everyone; never what's lent.
    private func keeps(_ l: Lookups, _ viewer: Viewer) -> (String) -> Bool {
        if l.lent { return { _ in false } }
        if viewer.keepsAll { return { _ in true } }
        let theirs = Set([viewer.own.map(userFolder), viewer.streams.map(streamFolder)].compactMap { $0?.standardizedFileURL.path })
            .union(viewer.own == nil ? roots : [])
        return { album in l.roots[album].map(theirs.contains) == true && !l.borrowed.contains(album) }
    }

    private static func marked(_ tracks: [CatalogTrack], keep: Bool?) -> [CatalogTrack] {
        tracks.map { var t = $0; t.keep = keep; return t }
    }

    /// Every song of these, each saying whether it's this viewer's to keep.
    private func songs(_ all: [Lookups], _ viewer: Viewer) -> [CatalogTrack] {
        all.flatMap { l in
            let keeps = keeps(l, viewer)
            return l.tracks.flatMap { Self.marked($0.value, keep: keeps($0.key)) }
        }
    }

    /// Whose music is under a top folder: the library's is the owner's, a music/users folder's is that person's. nil
    /// for the server's own music folders and for streams.
    private func whose(_ root: String, _ viewer: Viewer) -> String? {
        if root == library { return viewer.owner }
        return ([viewer.own].compactMap { $0 } + viewer.friends).first { userFolder($0).standardizedFileURL.path == root }
    }

    private func userFolder(_ user: String) -> URL { config.music.appending(path: "users/\(fileSafe(user))") }
    private func streamFolder(_ user: String) -> URL { config.music.appending(path: "stream/\(fileSafe(user))") }

    // MARK: What friends play and pick

    /// Where someone has a song: its id, its album's, and the album's folder when it's an album somebody brought.
    struct Place: Sendable {
        var track: String
        var album: String
        var brought: String?
        var song: CatalogTrack?
        /// The very copy, or one just like it (`Closeness.exact`).
        var exact: Bool
    }

    /// How near a copy here is to the song somebody plays. The same recording is often on two albums, with another cover and
    /// another master: theirs first, then the title as they have it, then a lossless one, then the nearest length.
    private struct Closeness: Comparable {
        /// Off the same album and as long, or lent to them as that. To hear it together, it's as good as the same file.
        let exact: Bool
        /// Close enough in length to hear it together at all.
        let near: Bool
        private let marks: [Double]

        init(_ song: CatalogTrack, on albums: [String], lent: Bool, to play: Social.Play) {
            func plain(_ s: String) -> String { s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber } }
            let theirs = play.album.map(plain) ?? "", edition = ServerPlaylists.key(play.album ?? "")
            // Another edition of the album is nearer than another album.
            let album: Double = theirs.isEmpty ? 0 : albums.contains { plain($0) == theirs } ? 2 : !edition.isEmpty && albums.contains { ServerPlaylists.key($0) == edition } ? 1 : 0
            let off = play.seconds.flatMap { $0 > 0 && song.seconds > 0 ? abs($0 - song.seconds) : nil }, close = off.map { $0 <= SongName.near } ?? true
            // Phones measure some files differently, and what's lent was sent as this.
            exact = album == 2 ? close || lent : theirs.isEmpty && close
            near = close || exact
            marks = [exact ? 1 : 0, album, plain(play.title) == plain(song.title) ? 1 : 0, song.format.isLossless ? 1 : 0, -(off ?? 0)]
        }

        static func < (a: Closeness, b: Closeness) -> Bool { a.marks.lexicographicallyPrecedes(b.marks) }
    }

    /// Songs somebody named, each as this viewer has it. `together`: to hear at the same time as others, so another edit of
    /// it isn't it, and `FoundSong.exact` says whether it's the copy that's played.
    func found(_ names: [SongName], for viewer: Viewer, together: Bool = false) async -> [FoundSong] {
        func play(_ s: SongName) -> Social.Play { Social.Play(title: s.title, artist: s.artist, album: s.album, seconds: s.seconds, at: 0, track: s.track) }
        let places = await places(of: Set(names.map(play)), for: viewer, together: together)
        return names.map { name in
            let place = places[play(name)]
            var song = FoundSong(name, track: place?.song, albumID: place?.album)
            if together { song.exact = place?.exact ?? false }
            return song
        }
    }

    /// Where these plays are in this viewer's own catalogue: by the song's id if it's one they can see, else the song
    /// there that has its title, artist and length, off the album they play it from if it's on several (`Closeness`).
    /// Left out when there's none.
    func places(of plays: Set<Social.Play>, for viewer: Viewer, together: Bool = false) async -> [Social.Play: Place] {
        guard !plays.isEmpty else { return [:] }
        await refresh()
        let all = [shared] + (await others(viewer))
        var out: [Social.Play: Place] = [:]
        for play in plays {
            var hit = play.track.flatMap { id in all.first { $0.albumOf[id] != nil }.map { ($0, id) } }, exact = true
            if hit == nil {
                let wanted = ImportTrack(title: play.title, artist: play.artist ?? "", album: play.album,
                                         seconds: play.seconds.flatMap { Int(exactly: $0.rounded(.down)) }, isrc: nil)
                var best: Closeness?
                for l in all {
                    for song in l.finder.all(wanted) {
                        let close = Closeness(song, on: [l.tagged[song.id], l.albumOf[song.id].flatMap { l.titles[$0] }].compactMap { $0 }, lent: l.lent, to: play)
                        if close.near || !together, best.map({ $0 < close }) ?? true { (best, hit) = (close, (l, song.id)) }
                    }
                }
                exact = best?.exact ?? false
            }
            guard let (l, id) = hit, let album = l.albumOf[id] else { continue }
            var song = l.tracks[album]?.first { $0.id == id }
            song?.keep = keeps(l, viewer)(album)
            out[play] = Place(track: id, album: album, brought: l.came[album] == nil ? nil : l.folders[album], song: song, exact: exact)
        }
        return out
    }

    /// The songs this viewer can play whose title and artist have all of these words, those with them in the title first.
    func songs(matching words: String, for viewer: Viewer, limit: Int = 40) async -> [FoundSong] {
        func plain(_ s: String) -> String { s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }
        let wanted = plain(String(words.prefix(100))).split(whereSeparator: \.isWhitespace)
        guard !wanted.isEmpty else { return [] }
        await refresh()
        var titled: [FoundSong] = [], credited: [FoundSong] = []
        for l in [shared] + (await others(viewer)) {
            let keeps = keeps(l, viewer)
            for album in l.albums {
                for var track in l.tracks[album.id] ?? [] {
                    let title = plain(track.title), all = title + " " + plain(track.artist ?? album.artist ?? "")
                    guard wanted.allSatisfy({ all.contains($0) }) else { continue }
                    track.keep = keeps(album.id)
                    let song = FoundSong(SongName(title: track.title, artist: track.artist ?? album.artist, album: album.title, seconds: track.seconds), track: track, albumID: album.id)
                    if wanted.allSatisfy({ title.contains($0) }) { titled.append(song) } else if credited.count < limit { credited.append(song) }
                    if titled.count == limit { return titled }
                }
            }
        }
        return Array((titled + credited).prefix(limit))
    }

    /// Which of these albums this viewer can see.
    func visible(_ albums: Set<String>, for viewer: Viewer) async -> Set<String> {
        guard !albums.isEmpty else { return [] }
        await refresh()
        let all = [shared] + (await others(viewer))
        return albums.filter { id in all.contains { $0.folders[id] != nil } }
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
    /// user's own folder and their streams: them. Music somebody shares: only the one whose it is, so not even the
    /// server's owner from their phone.
    private func refusal(_ root: String, _ viewer: Viewer) -> String? {
        if root == library {
            return viewer.own == nil ? nil : "That's in the library everyone on this server shares: only its owner can delete it."
        }
        if roots.contains(root) || root.isEmpty {
            return "That's in one of the server's own music folders. Homespun doesn't delete from those: do it on the server itself."
        }
        let theirs = [viewer.own.map(userFolder), viewer.streams.map(streamFolder)].compactMap { $0?.standardizedFileURL.path }
        return theirs.contains(root) ? nil : "That's music someone shares with you: only they can delete it."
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
    /// viewer, and theirs). A friend's copy doesn't stand in: it's gone the day they stop sharing.
    func losses(of ids: Set<String>, lists: [(viewer: Viewer, wanted: [ServerPlaylists.Wanted])]) async -> [String: [String]] {
        await refresh()
        var out: [String: [String]] = [:]
        for (viewer, wanted) in lists where !wanted.isEmpty {
            var alone = viewer
            alone.friends = []
            // With what friends share, for a friend's song the playlist plays; and without, for the owner's own.
            for viewer in viewer.friends.isEmpty ? [viewer] : [viewer, alone] {
                let all = ([shared] + (await others(viewer)).filter { !$0.lent }).flatMap { $0.tracks.values.flatMap { $0 } }
                guard all.contains(where: { ids.contains($0.id) }) else { continue }
                let before = ServerPlaylists.Finder(all), after = ServerPlaylists.Finder(all.filter { !ids.contains($0.id) })
                for list in wanted {
                    for song in list.tracks {
                        guard let had = before.find(song), ids.contains(had.id), after.find(song) == nil else { continue }
                        if !(out[had.id] ?? []).contains(list.name) { out[had.id, default: []].append(list.name) }
                    }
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
                // Played again: a song that isn't kept stays another week from now, one that's lent another month.
                if l.lent, let folder = l.albumOf[id].flatMap({ l.folders[$0] }) {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: folder)
                } else {
                    await shelf?.touch(path: path)
                }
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
        let finder = ServerPlaylists.Finder(songs([shared] + (await others(viewer)).filter { !$0.lent }, viewer))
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
            album.keep = tracks.contains { $0.keep == true }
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

    // MARK: How long music stays

    /// Something the server filed itself, old enough to go (Retention): a whole album, or one loose song.
    struct Filed: Sendable {
        var doomed: Doomed
        /// Whose it is: the library's (the owner's), or a user's own folder.
        var viewer: Viewer
        /// When it came onto the server: an album's newest file, a loose song's own.
        var arrived: Double
        var album: Bool
    }

    /// What the server filed itself (music/library, and `users`' music/users folders) that came before `cutoff`: whole
    /// albums, dated by their newest file, and loose songs one by one. Never anything in the server's own music folders
    /// (MEMUSIC_LIBRARY_PATHS): those are the owner's to look after.
    func filed(before cutoff: Double, users: [String]) async -> [Filed] {
        await refresh()
        var sets: [(lookups: Lookups, viewer: Viewer, top: String)] = [(shared, Viewer(), library)]
        for user in users {
            let folder = userFolder(user)
            if let l = await lookups(folder, streams: false) { sets.append((l, Viewer(own: user, streams: user), folder.standardizedFileURL.path)) }
        }
        var out: [Filed] = []
        for (l, viewer, top) in sets {
            for album in l.albums {
                guard let root = l.roots[album.id], Self.resolved(root) == Self.resolved(top) else { continue }
                let dated = (l.tracks[album.id] ?? []).compactMap { t in l.files[t.id].map { (track: t, path: $0, when: Self.modified($0)) } }
                if album.loose == true {
                    for song in dated where song.when < cutoff {
                        out.append(Filed(doomed: Doomed(title: song.track.title, tracks: [song.track], paths: [song.track.id: song.path],
                                                        roots: [song.track.id: root]),
                                         viewer: viewer, arrived: song.when, album: false))
                    }
                } else if let newest = dated.map(\.when).max(), newest < cutoff {
                    var doomed = Doomed(title: album.title, folder: l.folders[album.id])
                    for song in dated {
                        doomed.tracks.append(song.track)
                        doomed.paths[song.track.id] = song.path
                        doomed.roots[song.track.id] = root
                    }
                    out.append(Filed(doomed: doomed, viewer: viewer, arrived: newest, album: true))
                }
            }
        }
        return out
    }

    /// When a file last changed: for what the server filed, when it arrived (moving it into place keeps the date).
    private static func modified(_ path: String) -> Double {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? .infinity
    }

    // MARK: Building

    /// The index rescans itself when it's ten minutes old (or invalidated); the lookups are rebuilt from it at most
    /// once a minute.
    private func refresh() async {
        if let build = shared.build, build.timeIntervalSinceNow > -60 { return }
        let noted = await provenance?.entries ?? [:]
        shared = Self.lookups(await index.snapshot(), roots: roots, filed: library, noted: noted)
    }

    /// What this viewer sees besides the library, of the folders that exist: their own, then the ones shared with them,
    /// so their own copy of a song comes first.
    private func others(_ viewer: Viewer) async -> [Lookups] {
        var out: [Lookups] = []
        if let own = viewer.own, let l = await lookups(userFolder(own), streams: false) { out.append(l) }
        if let user = viewer.streams, let l = await lookups(streamFolder(user), streams: true) { out.append(l) }
        // Two names can come to one folder ("A:B" and "A-B"): each folder once.
        var had: Set<String> = Set([viewer.own.map(fileSafe)].compactMap { $0 })
        for friend in viewer.friends where had.insert(fileSafe(friend)).inserted {
            if let l = await lookups(userFolder(friend), streams: false) { out.append(l) }
        }
        // Last: a copy that stays comes before one that goes.
        if let user = viewer.lent, let l = await lookups(config.lent.appending(path: Self.lentName(user)), streams: false, lent: true) { out.append(l) }
        return out
    }

    /// Somebody's folder in music/lent. Not by their name alone: two names can come to one folder.
    static func lentName(_ user: String) -> String { stableID("u", user) }

    /// Counts those, by folder: what was looked up while one came may not have it.
    private var lent: [String: Int] = [:]

    /// Something was lent to them, or is gone.
    func lentChanged(_ user: String) async {
        let key = config.lent.appending(path: Self.lentName(user)).standardizedFileURL.path
        lent[key, default: 0] += 1
        await folders[key]?.index.invalidate()
        folders[key]?.lookups.build = nil
    }

    /// A folder outside the library: indexed the first time, then kept up the same way. `streams`: what was played
    /// from search and not kept, so each entry says when it goes.
    private func lookups(_ folder: URL, streams: Bool, lent: Bool = false) async -> Lookups? {
        let key = folder.standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: key) else { return nil }
        if folders[key] == nil {
            let name = folder.pathComponents.suffix(2).map(fileSafe).joined(separator: "-")
            folders[key] = (LibrarySource(roots: [folder], cache: config.data.appending(path: "catalog-index-\(name).json")), Lookups())
        }
        guard let entry = folders[key] else { return nil }
        if let build = entry.lookups.build, build.timeIntervalSinceNow > -60 { return entry.lookups }
        let came = self.lent[key], noted = streams || lent ? [:] : await provenance?.entries ?? [:]
        var built = Self.lookups(await entry.index.snapshot(), roots: [key], singlesLoose: streams, filed: streams || lent ? nil : key, noted: noted)
        built.lent = lent
        if lent {
            for (id, file) in built.files {
                let note = URL(fileURLWithPath: file).deletingLastPathComponent().appending(path: Lending.called)
                if let song = (try? Data(contentsOf: note)).flatMap({ try? JSONDecoder().decode(SongName.self, from: $0) }), let album = song.album { built.tagged[id] = album }
            }
            for i in built.albums.indices { built.albums[i].lent = true }
            for key in built.tracks.keys { for i in built.tracks[key]!.indices { built.tracks[key]![i].lent = true } }
        }
        if streams, let entries = await provenance?.entries, !entries.isEmpty {
            built.borrowed = Set(built.folders.filter { entries[Self.resolved($0.value)] != nil }.keys)
        }
        if streams, let shelf {
            for i in built.albums.indices {
                let files = (built.tracks[built.albums[i].id] ?? []).compactMap { built.files[$0.id] }
                built.albums[i].expires = await shelf.expiry(of: files)
            }
        }
        if self.lent[key] != came { built.build = nil }
        folders[key]?.lookups = built
        return built
    }

    /// `singlesLoose`: a folder holding one song is that song, not an album (what was played from search: a song
    /// gets a folder of its own there). `filed`: the top folder the server files into, whose albums somebody brought;
    /// `noted`: what was written down about them.
    private static func lookups(_ folders: [LibrarySource.Album], roots: Set<String>, singlesLoose: Bool = false,
                                filed: String?, noted: [String: Provenance.Entry]) -> Lookups {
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
                l.albumOf[tid] = id
                l.tagged[tid] = t.album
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
            l.titles[id] = entry.title
            guard !loose, let filed, l.roots[id] == filed else { continue }
            if let note = noted[at] {
                l.came[id] = (note.user, note.at)
            } else if let newest = folder.tracks.compactMap(\.modified).max() {
                l.came[id] = (nil, newest)
            }
        }
        l.albums.sort { ($0.artist ?? "", $0.title) < ($1.artist ?? "", $1.title) }
        l.finder = LazyFinder(l.albums.flatMap { l.tracks[$0.id] ?? [] })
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
