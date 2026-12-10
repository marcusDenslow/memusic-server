import Foundation
import MeMusicCore

/// Where music can come from: the server's plugins. Searching and fetching are the source's business; everything
/// after the files land (the check, retries, the cover, the inbox, delivery) is the same for every source.
///
/// Built in: `LibrarySource` (a folder of music you already have). Separate modules: `SoulseekSource` (slskd).
/// Writing another one (Navidrome, Lidarr, a Bandcamp collection…) means implementing this and registering it in
/// `memusic`'s `Sources.fromEnvironment`.
public protocol Source: Sendable {
    /// Stored with every request ("library", "soulseek"), so it must never change.
    var id: String { get }
    /// For logs and the command line: "Your library", "Soulseek".
    var name: String { get }
    /// Whether finished requests are archived into the server's own library folder after delivery. A source that
    /// copies from a library the user already has says no, so nothing is stored twice.
    var archivesDeliveries: Bool { get }

    /// Usable right now? (Logged in, folder mounted…) For `GET /v1/info` and `memusic status`.
    func status() async -> SourceStatus

    /// Results for a query as they arrive: each element is this source's whole ranked list so far (albums first),
    /// and the stream finishes when there's nothing more to wait for.
    func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error>

    /// Other copies of the same thing, best first, from the same search: what a request falls back on when its copy
    /// fails or turns out fake.
    func alternatives(to offer: Offer) async -> [Offer]

    /// Gets the offer's files into `directory` (which exists and is empty). Reports as it goes; throws
    /// `FetchFailure` with a reason a person can read when it can't. Restarting after a server restart must work:
    /// pick up a transfer that's already under way rather than asking twice.
    func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws

    /// Abandons a fetch and tidies up at the source.
    func cancel(_ offer: Offer) async
}

public struct SourceResults: Sendable {
    public var offers: [Offer]
    /// How many answered (peers that responded, servers that replied…), for "N answered".
    public var answered: Int

    public init(offers: [Offer], answered: Int) {
        self.offers = offers
        self.answered = answered
    }
}

public typealias SourceStatus = ServerInfo.SourceState

/// A result as the server keeps it: what the phone sees, plus whatever the source needs to fetch it later (which
/// peer has it, which file in the library…), as JSON the source wrote itself. The payload never leaves the server.
public struct Offer: Codable, Sendable {
    public var candidate: Candidate
    public var payload: Data

    public init(candidate: Candidate, payload: Data) {
        self.candidate = candidate
        self.payload = payload
    }

    public init(candidate: Candidate, payload: some Encodable) throws {
        self.candidate = candidate
        self.payload = try JSONEncoder().encode(payload)
    }

    public func decode<T: Decodable>(_: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: payload)
    }
}

public enum FetchEvent: Sendable {
    /// A line in the request's story. `stage`: "ask", "queue", "download".
    case note(stage: String, text: String)
    case progress(fraction: Double, speed: Double?, eta: Double?, place: Int?)
    case files([Job.FileProgress])
}

/// Why a fetch gave up, in words for the request's story ("The sharer no longer has this file").
public struct FetchFailure: LocalizedError, Sendable {
    public var reason: String
    public var errorDescription: String? { reason }

    public init(_ reason: String) { self.reason = reason }
}

/// Lowercase letters and digits only: for matching names written differently across sources.
func comparable(_ s: String) -> String {
    s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
}

/// Stable, and says nothing about what it was made from: FNV-1a, 64 bits.
public func stableID(_ prefix: String, _ text: String) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in text.utf8 {
        hash ^= UInt64(byte)
        hash &*= 0x0000_0100_0000_01b3
    }
    return prefix + String(hash, radix: 36)
}
