import Foundation

/// What checking a download found. For an album the worst track decides.
///
/// The case names are the Codable keys: the Helper keeps these in inbox-v2.json, so renaming a case orphans what's
/// saved there.
public enum Verdict: Codable, Equatable, Hashable, Sendable {
    case waiting
    case checking
    case lossless
    case upsampled // hi-res file holding a CD-quality master
    case transcode(Double) // kHz where the cliff is
    case unplayable // Apple's decoder refuses it: meMusic couldn't play it
    case lossy // MP3/AAC on purpose: playable, nothing to verify
    case unchecked(String)

    /// Worst wins when tracks disagree: one bad track flags the album.
    public var severity: Int {
        switch self {
        case .unplayable: 5
        case .transcode: 4
        case .upsampled: 2
        case .lossless: 1
        default: 0
        }
    }
}
