import Foundation

/// The start of a file, for the spectrum and the block grid.
public struct DecodedAudio: Sendable {
    /// The channels summed (not averaged: only relative levels are used).
    public var samples: [Float]
    /// The first one or two channels by themselves, full scale ±1. Empty above `BlockGrid.highestRate`, where nothing
    /// looks at them and they'd be large.
    public var channels: [[Float]]
    public var sampleRate: Double

    public init(samples: [Float], channels: [[Float]] = [], sampleRate: Double) {
        self.samples = samples
        self.channels = channels
        self.sampleRate = sampleRate
    }
}

/// Turns a file into samples. Returning nil means "won't play": that's the playability half of the check, so a
/// decoder should refuse whatever the iPhone's decoder would refuse.
public protocol AudioDecoder: Sendable {
    /// Up to the first `seconds` of `url`, or nil when it can't be decoded.
    func decode(_ url: URL, seconds: Double) -> DecodedAudio?
}

#if canImport(AVFoundation) && canImport(Accelerate)
import Accelerate
import AVFoundation

/// Apple's decoder: the one meMusic plays through, so a file it rejects really won't play on the phone.
public struct AVFoundationDecoder: AudioDecoder {
    public init() {}

    public func decode(_ url: URL, seconds: Double) -> DecodedAudio? {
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
        let single = rate > BlockGrid.highestRate ? [] : (0 ..< min(2, count)).map { Array(UnsafeBufferPointer(start: channels[$0], count: length)) }
        return DecodedAudio(samples: mono, channels: single, sampleRate: rate)
    }
}
#endif
