import Foundation

/// Extended M3U, written so other players read it too: paths relative to the file, an #EXTINF line per song, and the
/// description in a comment line they'll ignore.
///
/// Track ids are paths relative to the library root (the app's Documents/), and every playlist meMusic writes lives
/// one folder below it (Playlists/), so a line reads "../Music/Album/01 - Song.flac".
public enum M3U {
    public static let descriptionTag = "#MEMUSIC-DESCRIPTION:"
    /// Before a song that plays from a server: what it is, since there's no file here to read that from. Its path is its id
    /// ("../stream/memusic/<album>/<track>"), which other players find nothing at and pass over.
    public static let streamTag = "#MEMUSIC-STREAM:"

    /// A server's song, as a playlist remembers it.
    public struct Streamed: Codable, Sendable, Equatable {
        public var meta: TrackMeta
        /// The file's extension on the server ("flac").
        public var ext: String

        public init(meta: TrackMeta, ext: String) {
            self.meta = meta
            self.ext = ext
        }
    }

    /// The line before a server song's path; nil for a song that's a file here.
    public static func streamLine(_ track: Track) -> String? {
        guard track.id.hasPrefix("stream/") else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // One line whatever's in the tags: JSON writes a line break as \n.
        guard let data = try? encoder.encode(Streamed(meta: track.untouched.meta, ext: track.url.pathExtension)) else { return nil }
        return streamTag + String(decoding: data, as: UTF8.self)
    }

    public static func streamed(_ line: String) -> Streamed? {
        guard line.hasPrefix(streamTag) else { return nil }
        return try? JSONDecoder().decode(Streamed.self, from: Data(line.dropFirst(streamTag.count).utf8))
    }

    /// Writes the whole playlist. `root` is the folder the tracks' ids are relative to.
    public static func write(_ tracks: [Track], description: String?, to file: URL, root: URL) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text(for: tracks, description: description, from: relativePath(of: file, in: root))
            .write(to: file, atomically: true, encoding: .utf8)
    }

    /// `fileRel` is the playlist's own path relative to Documents, e.g. "Playlists/Road Trip.m3u8".
    public static func text(for tracks: [Track], description: String?, from fileRel: String) -> String {
        let depth = fileRel.split(separator: "/").count - 1
        let up = String(repeating: "../", count: depth)
        var lines = ["#EXTM3U"]
        if let description, !description.isEmpty {
            lines.append(descriptionTag + description.replacingOccurrences(of: "\n", with: " "))
        }
        lines += entries(for: tracks, prefix: up)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Two lines per song: #EXTINF, then the path (a server's song has one more between them, `streamTag`). `prefix` climbs from the playlist's folder to Documents ("../").
    public static func entries(for tracks: [Track], prefix: String) -> [String] {
        tracks.flatMap { t in
            ["#EXTINF:\(Int(t.duration.rounded())),\(t.artist.map { "\($0) - " } ?? "")\(t.title)", streamLine(t), prefix + t.id].compactMap { $0 }
        }
    }

    /// An existing playlist's text (nil when there's no file yet) with `tracks` added, skipping any already in it:
    /// at the top for Liked (newest first), at the end anywhere else. Everything already there is kept as it was,
    /// so this is safe on a playlist written by another player.
    public static func adding(_ tracks: [Track], to existing: String?, atTop: Bool, prefix: String = "../") -> String {
        var lines = (existing ?? "#EXTM3U\n").split(whereSeparator: \.isNewline).map(String.init)
        if lines.first != "#EXTM3U" { lines.insert("#EXTM3U", at: 0) }
        let present = Set(lines.filter { !$0.hasPrefix("#") }.map { $0.replacingOccurrences(of: prefix, with: "") })
        let fresh = entries(for: tracks.filter { !present.contains($0.id) }, prefix: prefix)
        if atTop {
            let header = lines.prefix { $0.hasPrefix("#EXTM3U") || $0.hasPrefix(descriptionTag) }.count
            lines.insert(contentsOf: fresh, at: header)
        } else {
            lines += fresh
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `url`'s path below `root` ("Playlists/Liked.m3u8"), symlinks resolved; just the file name when it isn't
    /// under `root` at all.
    public static func relativePath(of url: URL, in root: URL) -> String {
        let rootPath = root.resolvingSymlinksInPath().path + "/"
        let path = url.resolvingSymlinksInPath().path
        return path.hasPrefix(rootPath) ? String(path.dropFirst(rootPath.count)) : url.lastPathComponent
    }
}
