import Foundation
import MeMusicCore

/// Songs played with ▶ from search, and where each one's file is now, so `GET /v1/catalog/tracks/{id}` can serve it
/// before (and whether or not) the library index ever sees it.
///
/// A play-now request puts each track here the moment it passes its check, while it still sits in the inbox. When
/// the request is done its files move (into the library, or into music/stream when they aren't kept) and the entries
/// follow them. Songs that aren't kept go a week after they were last played; kept ones stay listed, so a phone
/// replaying one from its history finds it whatever the library index has made of it since. Entries whose file has
/// gone (deleted or moved by hand) are dropped.
actor Shelf {
    struct Entry: Codable {
        var path: String
        /// The album id it was offered in (`Job.playable`), for its cover.
        var album: String
        /// Who played it: only they (and the server's command line) can fetch it by this id.
        var user: String
        var keep: Bool
        /// When it was last fetched, seconds since 1970.
        var used: Double
    }

    struct Album: Codable {
        /// The folder its cover would be in; nil for a song, whose picture is in the file.
        var folder: String?
        var user: String
    }

    private struct Saved: Codable {
        var tracks: [String: Entry] = [:]
        var albums: [String: Album] = [:]
    }

    private let store: JSONFile<Saved>
    private var saved: Saved
    private var swept = Date.distantPast

    /// Not kept: gone this long after it was last played.
    static let unkeptLife: TimeInterval = 7 * 86400

    /// `file`: where it's kept (data/shelf.json).
    init(file: URL) {
        store = JSONFile(url: file)
        saved = store.load() ?? Saved()
    }

    // MARK: Filling it

    func add(track id: String, file: URL, album: String, folder: URL?, user: String, keep: Bool) {
        saved.tracks[id] = Entry(path: file.path, album: album, user: user, keep: keep, used: Date().timeIntervalSince1970)
        if saved.albums[album] == nil { saved.albums[album] = Album(folder: folder?.path, user: user) }
        store.save(saved)
    }

    /// A request's files moved (old path → new path; a file left out kept its name inside `target`): its entries
    /// follow. An album's cover is looked for in the new place, unless it went into a shared folder (`coverHere:
    /// false`, Songs).
    func moved(from folder: URL, to target: URL, renamed: [String: String] = [:], coverHere: Bool) {
        let prefix = folder.path + "/"
        var albums: Set<String> = []
        for (id, entry) in saved.tracks where entry.path.hasPrefix(prefix) {
            saved.tracks[id]?.path = renamed[entry.path]
                ?? target.appending(path: URL(fileURLWithPath: entry.path).lastPathComponent).path
            albums.insert(entry.album)
        }
        for id in albums { saved.albums[id]?.folder = coverHere ? target.path : nil }
        store.save(saved)
    }

    /// Everything still in a request's folder: a copy that was thrown out, or a request cancelled before it finished.
    func forget(_ folder: URL) {
        let prefix = folder.path + "/"
        let gone = saved.tracks.filter { $0.value.path.hasPrefix(prefix) }
        guard !gone.isEmpty else { return }
        for id in gone.keys { saved.tracks[id] = nil }
        let albums = Set(gone.values.map(\.album))
        for id in albums where !saved.tracks.values.contains(where: { $0.album == id }) { saved.albums[id] = nil }
        store.save(saved)
    }

    // MARK: Serving it

    /// `viewer` nil is the server's command line, which sees everyone's.
    func file(_ id: String, for viewer: String?) -> URL? {
        guard let entry = saved.tracks[id], viewer == nil || entry.user == viewer,
              FileManager.default.fileExists(atPath: entry.path) else { return nil }
        // Marked as used, at most once an hour: what keeps a song that isn't kept from expiring.
        let now = Date().timeIntervalSince1970
        if now - entry.used > 3600 {
            saved.tracks[id]?.used = now
            store.save(saved)
        }
        return URL(fileURLWithPath: entry.path)
    }

    /// The song's own picture, from the file.
    func picture(_ id: String, for viewer: String?) -> Data? {
        guard let url = file(id, for: viewer) else { return nil }
        if url.pathExtension.lowercased() == "flac" { return FLACReader.read(url, picture: true)?.picture }
        return FFmpeg.picture(url)
    }

    /// An album's cover image, once its folder has one (it came with the files, or was found when it finished).
    func cover(_ id: String, for viewer: String?) -> URL? {
        guard let album = saved.albums[id], viewer == nil || album.user == viewer, let folder = album.folder else { return nil }
        let images = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { AudioFiles.images.contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }
            .map { URL(fileURLWithPath: folder).appending(path: $0).path }
        return Catalog.pickCover(images).map { URL(fileURLWithPath: $0) }
    }

    /// One of these files was just played through the catalogue: it counts as played, so a song that isn't kept
    /// stays another week from now.
    func touch(path: String) {
        let now = Date().timeIntervalSince1970
        let path = Self.resolved(path)
        var changed = false
        for (id, entry) in saved.tracks where Self.resolved(entry.path) == path && now - entry.used > 3600 {
            saved.tracks[id]?.used = now
            changed = true
        }
        if changed { store.save(saved) }
    }

    /// When the server lets these files go (the last of them played a week before that); nil when any is kept or
    /// none is on the shelf.
    func expiry(of paths: [String]) -> Double? {
        let wanted = Set(paths.map(Self.resolved))
        let entries = saved.tracks.values.filter { wanted.contains(Self.resolved($0.path)) }
        guard !entries.isEmpty, !entries.contains(where: \.keep) else { return nil }
        return (entries.map(\.used).max() ?? 0) + Self.unkeptLife
    }

    /// A path with its links followed: the index and the pipeline may name the same file differently (/var and
    /// /private/var on a Mac).
    private static func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    // MARK: Tidying

    /// Deletes songs that weren't kept and haven't been played for a week, then forgets entries whose file has gone.
    /// Folders under `streamRoot` left empty (or holding only a cover) go too. At most once an hour.
    func sweep(streamRoot: URL, now: Date = .now) {
        guard now.timeIntervalSince(swept) > 3600 else { return }
        swept = now
        let fm = FileManager.default
        let cutoff = now.timeIntervalSince1970 - Self.unkeptLife
        var folders: Set<String> = []
        var changed = false
        for (id, entry) in saved.tracks {
            if !entry.keep, entry.used < cutoff {
                try? fm.removeItem(atPath: entry.path)
                folders.insert(URL(fileURLWithPath: entry.path).deletingLastPathComponent().path)
            }
            if !fm.fileExists(atPath: entry.path) {
                saved.tracks[id] = nil
                changed = true
            }
        }
        let used = Set(saved.tracks.values.map(\.album))
        for id in saved.albums.keys where !used.contains(id) {
            saved.albums[id] = nil
            changed = true
        }
        let root = streamRoot.path + "/"
        for folder in folders where folder.hasPrefix(root) {
            let left = ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).filter { !$0.hasPrefix(".") }
            if left.allSatisfy({ !AudioFiles.playable.contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }) {
                try? fm.removeItem(atPath: folder)
                log("removed \(URL(fileURLWithPath: folder).lastPathComponent) from music/stream: not played for a week")
            }
        }
        if changed { store.save(saved) }
    }
}
