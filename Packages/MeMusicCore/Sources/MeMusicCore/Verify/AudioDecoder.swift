import Foundation

/// The start of a file as one channel of samples, for the spectrum.
public struct DecodedAudio: Sendable {
    /// The channels summed (not averaged: only relative levels are used).
    public var samples: [Float]
    public var sampleRate: Double

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

/// Turns a file into samples. Returning nil means "won't play": that's the playability half of the check, so a
/// decoder should refuse whatever the iPhone's decoder would refuse.
public protocol AudioDecoder: Sendable {
    /// Up to the first `seconds` of `url`, mixed to mono, or nil when it can't be decoded.
    func decodeMono(_ url: URL, seconds: Double) -> DecodedAudio?
}

#if canImport(AVFoundation) && canImport(Accelerate)
import Accelerate
import AVFoundation

/// Apple's decoder: the one meMusic plays through, so a file it rejects really won't play on the phone.
public struct AVFoundationDecoder: AudioDecoder {
    public init() {}

    public func decodeMono(_ url: URL, seconds: Double) -> DecodedAudio? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let rate = format.sampleRate
        let frames = AVAudioFrameCount(min(Double(file.length), rate * seconds))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        // Some FLACs (ffmpeg's default output from MP3 input, for one) use block sizes Apple's decoder rejects with
        // 'fmt?'. Opening succeeds; reading fails. Never touch framePosition after that: it throws an ObjC exception.
        guard (try? file.read(into: buffer, frameCount: frames)) != nil, let channels = buffer.floatChannelData else { return nil }

        let length = Int(buffer.frameLength), count = Int(buffer.format.channelCount)
        var mono = [Float](repeating: 0, count: length)
        for c in 0 ..< count { vDSP_vadd(mono, 1, channels[c], 1, &mono, 1, vDSP_Length(length)) }
        return DecodedAudio(samples: mono, sampleRate: rate)
    }
}
#endif
