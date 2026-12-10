import Foundation

public extension Candidate {
    /// "FLAC 24/96", "FLAC", "MP3 320": the same wording as the Helper's quality chip.
    var label: String {
        Quality(codec: format, isLossless: bitrate == nil && ["FLAC", "ALAC", "WAV", "AIFF"].contains(format), bitDepth: bitDepth,
                sampleRate: sampleRate, kbps: bitrate, suspicious: flags.contains(.tooSmall)).label
    }
}
