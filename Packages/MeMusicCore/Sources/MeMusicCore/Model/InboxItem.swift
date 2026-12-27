import Foundation

/// Something checked and ready for the phone (`GET /v1/inbox`). The phone downloads each file, then reports the item
/// delivered and the server archives it.
public struct InboxItem: Codable, Hashable, Identifiable, Sendable {
    public struct File: Codable, Hashable, Identifiable, Sendable {
        /// For `GET /v1/files/{id}`.
        public var id: String
        /// Where it goes under the phone's Documents/Music: "Heaven or Las Vegas/01 - Cherry-coloured Funk.flac" for an
        /// album, "Songs/<file>" for a single song.
        public var path: String
        public var bytes: Int64

        public init(id: String, path: String, bytes: Int64) {
            self.id = id
            self.path = path
            self.bytes = bytes
        }
    }

    public var id: String
    public var kind: Candidate.Kind
    public var title: String
    public var artist: String?
    public var verdict: Verdict
    /// "FLAC 24/96"
    public var format: String?
    public var files: [File]
    /// A phone playlist to add it to.
    public var playlist: String?
    /// An upgrade to lossless: the phone's id for what it replaces (`Job.replaces`). The phone moves playlists, likes
    /// and history over to the new files and lets the old ones go.
    public var replaces: String?
    /// The device looking asked for it itself, or is its person's only one. A Mac takes only these. nil from a server that
    /// doesn't keep track (without "devices" in `ServerInfo.features`).
    public var mine: Bool?

    public init(id: String, kind: Candidate.Kind, title: String, artist: String?, verdict: Verdict, format: String?,
                files: [File], playlist: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.artist = artist
        self.verdict = verdict
        self.format = format
        self.files = files
        self.playlist = playlist
    }
}
