import Foundation

/// One search result as the phone receives it: text only, already ranked by the server. Where exactly it comes from
/// stays on the server (the plugin's payload); `id` is enough to ask for it.
///
///     { "id": "c_8f2…", "source": "folder", "kind": "album",
///       "title": "Heaven or Las Vegas", "artist": "Cocteau Twins",
///       "files": 10, "bytes": 297000000, "seconds": 2240,
///       "format": "FLAC", "bitDepth": 16, "sampleRate": 44100,
///       "tier": 0, "flags": ["coverIncluded"],
///       "availability": { "freeSlot": true, "queue": 0, "speed": 4200000 } }
public struct Candidate: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case album, song
    }

    /// A string rather than an enum, so a phone on an older build still decodes results carrying a flag it doesn't
    /// know yet (it just doesn't show a chip for it).
    public struct Flag: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// The folder has a cover image, so none has to be looked up.
        public static let coverIncluded = Flag(rawValue: "coverIncluded")
        /// Says lossless but is too small for its length: almost always a renamed or re-encoded MP3. Ranked last.
        public static let tooSmall = Flag(rawValue: "tooSmall")
    }

    /// Whether you'd get it soon: a free upload slot starts now, a queue means waiting behind other people.
    public struct Availability: Codable, Hashable, Sendable {
        public var freeSlot: Bool
        public var queue: Int
        public var speed: Int // bytes/s

        public init(freeSlot: Bool, queue: Int, speed: Int) {
            self.freeSlot = freeSlot
            self.queue = queue
            self.speed = speed
        }
    }

    public var id: String
    /// The source it came from: "library" (the built-in folder) or a plugin's id ("lidarr").
    public var source: String
    public var kind: Kind
    public var title: String
    public var artist: String?
    public var files: Int
    public var bytes: Int64
    public var seconds: Int?
    /// Codec: "FLAC", "ALAC", "WAV", "AIFF", "MP3", "AAC".
    public var format: String
    public var bitDepth: Int?
    public var sampleRate: Int?
    /// Lossy only, in kbps: the effective one (size × 8 ÷ length), which a source can't misreport.
    public var bitrate: Int?
    /// 0 lossless · 1 MP3 320 / AAC 256+ · 2 MP3 V0–256 · 3 lower, or a likely fake. That's `4 − Quality.tier`:
    /// the API counts up from the best so a new tier can be added at the bottom without renumbering.
    public var tier: Int
    public var flags: [Flag]
    public var availability: Availability
    /// Albums: the year from the folder name, when it had one.
    public var year: String?
    /// Songs: "Artist · Album (Year)", where it was found.
    public var context: String?
    /// How many people share this same thing (the best copy is the one offered).
    public var copies: Int?
    /// false: it's in the server owner's own folder and the one searching isn't them, so it can be played (`JobRequest.stream`)
    /// but not kept when only their own music is theirs to keep (`KeepRule`). nil from servers without "keeps". From a source whose
    /// music is the owner's (`Source.archivesDeliveries` false) to the server: true for what it would still have to find.
    public var keep: Bool?

    public init(id: String, source: String, kind: Kind, title: String, artist: String?, files: Int, bytes: Int64,
                seconds: Int?, format: String, bitDepth: Int?, sampleRate: Int?, bitrate: Int?, tier: Int,
                flags: [Flag], availability: Availability) {
        self.id = id
        self.source = source
        self.kind = kind
        self.title = title
        self.artist = artist
        self.files = files
        self.bytes = bytes
        self.seconds = seconds
        self.format = format
        self.bitDepth = bitDepth
        self.sampleRate = sampleRate
        self.bitrate = bitrate
        self.tier = tier
        self.flags = flags
        self.availability = availability
    }
}
