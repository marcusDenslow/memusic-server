import Foundation
import MeMusicCore

/// What was deleted from a phone (`POST /v1/catalog/remove`), kept a week in music/.trash so it can be put back
/// (`POST /v1/catalog/restore/{id}`), then gone for good. Each entry is a list of moves, undone in reverse: songs to
/// the trash, songs kept for a playlist's sake to the Songs folder beside them, and the album's folder (its cover and
/// whatever else) once nothing playable is left in it. A deleted playlist is only its imports, kept here as they were.
/// The trash sits under music/, on the same disk as the music, so a move is a rename.
actor Trash {
    struct Move: Codable, Sendable {
        var from: String
        var to: String
    }

    struct Entry: Codable, Sendable {
        var id: String
        var user: String
        var title: String
        var created: Double
        var moves: [Move]
        /// A deleted playlist's imports.
        var records: [Importer.Record]?
        /// Off the server to make room (`Clearing`): a phone has it.
        var cleared: Bool?
    }

    static let life: TimeInterval = 7 * 86400

    private let dir: URL
    private let store: JSONFile<[Entry]>
    private var entries: [Entry]

    init(config: ServerConfig) {
        dir = config.music.appending(path: ".trash")
        store = JSONFile(url: config.data.appending(path: "trash.json"))
        entries = store.load() ?? []
    }

    /// Deletes songs: `files` to the trash; `keep` (path → the top folder it's under) to that folder's Songs, unless
    /// it's there already; then `folder`, if nothing playable is left in it and it isn't one of the top folders
    /// (`roots`) itself, and its parent if that's left empty. All or nothing: a move that fails puts back the ones
    /// before it. Returns the entry's id.
    func throwAway(title: String, user: String, files: [String], keep: [String: String], folder: String?, roots: Set<String>, cleared: Bool = false) throws -> String {
        let fm = FileManager.default
        let id = "t" + randomToken(10)
        let base = dir.appending(path: id)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        var moves: [Move] = []
        do {
            for (path, root) in keep.sorted(by: { $0.key < $1.key }) {
                let songs = URL(fileURLWithPath: root).appending(path: "Songs")
                if Self.same(URL(fileURLWithPath: path).deletingLastPathComponent().path, songs.path) { continue }
                let target = Self.unused(songs.appending(path: URL(fileURLWithPath: path).lastPathComponent))
                try Self.move(path, to: target.path)
                moves.append(Move(from: path, to: target.path))
            }
            for (n, path) in files.enumerated() {
                let target = base.appending(path: "\(n)-\(URL(fileURLWithPath: path).lastPathComponent)").path
                try Self.move(path, to: target)
                moves.append(Move(from: path, to: target))
            }
            if let folder, !Self.isTop(folder, of: roots), Self.nothingPlayable(in: folder) {
                let target = base.appending(path: "folder-\(URL(fileURLWithPath: folder).lastPathComponent)").path
                try Self.move(folder, to: target)
                moves.append(Move(from: folder, to: target))
                // Its artist's folder, left empty: that goes too (putting the album back makes it again).
                let parent = URL(fileURLWithPath: folder).deletingLastPathComponent()
                if !Self.isTop(parent.path, of: roots),
                   ((try? fm.contentsOfDirectory(atPath: parent.path)) ?? ["x"]).allSatisfy({ $0.hasPrefix(".") }) {
                    try? fm.removeItem(at: parent)
                }
            }
        } catch {
            for move in moves.reversed() { try? Self.move(move.to, to: move.from) }
            try? fm.removeItem(at: base)
            throw error
        }
        entries.append(Entry(id: id, user: user, title: title, created: Date().timeIntervalSince1970, moves: moves, cleared: cleared ? true : nil))
        store.save(entries)
        return id
    }

    /// A deleted playlist: its imports, to put back.
    func keep(playlist title: String, user: String, records: [Importer.Record]) -> String {
        let id = "t" + randomToken(10)
        entries.append(Entry(id: id, user: user, title: title, created: Date().timeIntervalSince1970, moves: [], records: records))
        store.save(entries)
        return id
    }

    /// Puts it all back where it was. `user` nil is the server's command line, which can put back anyone's.
    func restore(_ id: String, user: String?) -> Entry? {
        guard let i = entries.firstIndex(where: { $0.id == id && (user == nil || $0.user == user) }) else { return nil }
        let entry = entries.remove(at: i)
        for move in entry.moves.reversed() where !FileManager.default.fileExists(atPath: move.from) {
            do { try Self.move(move.to, to: move.from) } catch { log("couldn't put back \(move.from): \(error.localizedDescription)") }
        }
        try? FileManager.default.removeItem(at: dir.appending(path: id))
        store.save(entries)
        log("“\(entry.title)” put back")
        return entry
    }

    /// Gone for good, now.
    func forget(_ id: String) {
        guard entries.contains(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: dir.appending(path: id))
        entries.removeAll { $0.id == id }
        store.save(entries)
    }

    /// The disk is nearly full: what's only here because it was cleared goes for good, the oldest first, until that's so many bytes.
    /// Returns how many it was.
    func empty(cleared need: Int64) -> Int64 {
        var freed: Int64 = 0
        for entry in entries.filter({ $0.cleared == true }).sorted(by: { $0.created < $1.created }) where freed < need {
            freed += entry.moves.reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.to))?[.size] as? NSNumber)?.int64Value ?? 0) }
            forget(entry.id)
        }
        return freed
    }

    /// Empties what's been in the trash a week.
    func purge(now: Date = .now) {
        let cutoff = now.timeIntervalSince1970 - Self.life
        let old = entries.filter { $0.created < cutoff }
        guard !old.isEmpty else { return }
        for entry in old {
            try? FileManager.default.removeItem(at: dir.appending(path: entry.id))
            log("“\(entry.title)” emptied from the trash")
        }
        entries.removeAll { $0.created < cutoff }
        store.save(entries)
    }

    // MARK: Moving

    /// A rename, or a copy and delete across disks.
    private static func move(_ from: String, to: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: URL(fileURLWithPath: to).deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try fm.moveItem(atPath: from, toPath: to)
        } catch {
            try fm.copyItem(atPath: from, toPath: to)
            try fm.removeItem(atPath: from)
        }
    }

    private static func nothingPlayable(in folder: String) -> Bool {
        guard let walker = FileManager.default.enumerator(atPath: folder) else { return true }
        for case let name as String in walker where AudioFiles.playable.contains(URL(fileURLWithPath: name).pathExtension.lowercased()) {
            return false
        }
        return true
    }

    /// Whether `path` is one of the top folders the songs were under (never removed, even empty).
    private static func isTop(_ path: String, of roots: Set<String>) -> Bool {
        roots.contains { same($0, path) } || roots.isEmpty
    }

    /// The same folder, links followed (/var and /private/var on a Mac).
    private static func same(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).resolvingSymlinksInPath().standardizedFileURL.path
            == URL(fileURLWithPath: b).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// "Song.flac", or "Song 2.flac" if that's taken.
    private static func unused(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension, dir = url.deletingLastPathComponent()
        var n = 2
        while true {
            let next = dir.appending(path: ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            if !FileManager.default.fileExists(atPath: next.path) { return next }
            n += 1
        }
    }
}
