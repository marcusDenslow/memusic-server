#if os(macOS) || os(Linux)
import Foundation

/// Decoding and tag reading through ffmpeg/ffprobe, for the server on Linux (they ship in its Docker image).
public enum FFmpeg {
    /// Apple's FLAC decoder (and so the iPhone) refuses blocks shorter than this. ffmpeg's FLAC made from MP3 input
    /// uses 47-sample blocks; everything from 192 up plays (checked on macOS against AVAudioFile, sizes 16…16384).
    public static let appleMinimumBlockSize = 192

    /// Whether the iPhone could play it, as far as can be told without Apple's decoder: a FLAC needs blocks Apple
    /// accepts, and ffmpeg has to decode it at all (checked by `decode`).
    public static func iPhoneAccepts(flac url: URL) -> Bool {
        guard let info = FLACReader.read(url) else { return false }
        return info.minBlockSize >= appleMinimumBlockSize
    }

    // MARK: Probe

    public struct Probe: Sendable {
        public var codec: String // ffprobe's name: "flac", "alac", "mp3", "aac", "pcm_s16le"…
        public var sampleRate: Double
        public var bitDepth: Int?
        public var duration: TimeInterval
        public var bitRate: Int? // bits/s
        public var tags: [String: String] // keys upper-cased: TITLE, ARTIST, ALBUM, TRACK…

        /// The app's AudioFormat for it.
        public var format: AudioFormat {
            switch codec {
            case "flac": AudioFormat(codec: "FLAC", sampleRate: sampleRate, bitDepth: bitDepth)
            case "alac": AudioFormat(codec: "ALAC", sampleRate: sampleRate, bitDepth: bitDepth)
            case "mp3": AudioFormat(codec: "MP3", sampleRate: sampleRate)
            case let c where c.hasPrefix("pcm_"): AudioFormat(codec: "WAV", sampleRate: sampleRate, bitDepth: bitDepth)
            default: AudioFormat(codec: "AAC", sampleRate: sampleRate)
            }
        }
    }

    public static func probe(_ url: URL) -> Probe? {
        let out = run("ffprobe", ["-v", "error", "-select_streams", "a:0", "-show_entries",
                                  "stream=codec_name,sample_rate,bits_per_raw_sample,bits_per_sample,bit_rate:format=duration,bit_rate:format_tags:stream_tags",
                                  "-of", "json", url.path], within: 30)
        guard out.status == 0 else { return nil }
        struct Output: Decodable {
            struct Stream: Decodable {
                let codec_name: String?
                let sample_rate: String?
                let bits_per_raw_sample: String?
                let bits_per_sample: Int?
                let bit_rate: String?
                let tags: [String: String]?
            }
            struct Format: Decodable {
                let duration: String?
                let bit_rate: String?
                let tags: [String: String]?
            }
            let streams: [Stream]?
            let format: Format?
        }
        guard let parsed = try? JSONDecoder().decode(Output.self, from: out.data), let stream = parsed.streams?.first,
              let codec = stream.codec_name else { return nil }
        var tags: [String: String] = [:]
        for (k, v) in (parsed.format?.tags ?? [:]).merging(stream.tags ?? [:], uniquingKeysWith: { a, _ in a }) {
            tags[k.uppercased()] = v
        }
        let depth = stream.bits_per_raw_sample.flatMap(Int.init) ?? stream.bits_per_sample.flatMap { $0 > 0 ? $0 : nil }
        return Probe(codec: codec, sampleRate: stream.sample_rate.flatMap(Double.init) ?? 0,
                     bitDepth: ["flac", "alac"].contains(codec) || codec.hasPrefix("pcm_") ? depth : nil,
                     duration: parsed.format?.duration.flatMap(Double.init) ?? 0,
                     bitRate: (stream.bit_rate ?? parsed.format?.bit_rate).flatMap(Int.init), tags: tags)
    }

    // MARK: Pictures

    /// The picture embedded in a file (MP3, M4A…), as stored: usually JPEG or PNG. nil when it has none.
    public static func picture(_ url: URL) -> Data? {
        let out = run("ffmpeg", ["-v", "error", "-i", url.path, "-an", "-map", "0:v:0", "-c:v", "copy", "-frames:v", "1",
                                 "-f", "image2pipe", "-"])
        return out.status == 0 && !out.data.isEmpty ? out.data : nil
    }

    // MARK: Running

    struct Output {
        let status: Int32
        let data: Data
    }

    /// Runs a tool found on PATH. stderr is thrown away (the tools run with -v error), so it can never fill a pipe
    /// while stdout is being read.
    /// `within`: stopped after so many seconds, for what should be done at once.
    static func run(_ tool: String, _ args: [String], within seconds: Double? = nil) -> Output {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = [tool] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return Output(status: -1, data: Data()) }
        let pid = p.processIdentifier, late = DispatchWorkItem { kill(pid, SIGKILL) }
        if let seconds { DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: late) }
        defer { late.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Output(status: p.terminationStatus, data: data)
    }

    /// Whether ffmpeg and ffprobe can be run at all.
    public static var available: Bool {
        run("ffmpeg", ["-version"]).status == 0 && run("ffprobe", ["-version"]).status == 0
    }
}

/// ffmpeg's decoder, standing in for Apple's on Linux. It decodes nearly anything, so FLACs also get the block-size
/// test Apple's decoder would fail.
public struct FFmpegDecoder: AudioDecoder {
    public init() {}

    public func decode(_ url: URL, seconds: Double) -> DecodedAudio? {
        let rate: Double
        if url.pathExtension.lowercased() == "flac" {
            guard let info = FLACReader.read(url), info.minBlockSize >= FFmpeg.appleMinimumBlockSize else { return nil }
            rate = info.sampleRate
        } else {
            guard let probe = FFmpeg.probe(url) else { return nil }
            rate = probe.sampleRate
        }
        guard rate > 0 else { return nil }
        let stereo = rate <= BlockGrid.highestRate
        let out = FFmpeg.run("ffmpeg", ["-nostdin", "-v", "error", "-i", url.path, "-map", "0:a:0", "-t", String(seconds),
                                        "-ac", stereo ? "2" : "1", "-f", "f32le", "-c:a", "pcm_f32le", "pipe:1"])
        guard out.status == 0, !out.data.isEmpty else { return nil }
        let samples = out.data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(out.data.count / MemoryLayout<Float>.size))
        }
        guard stereo else { return DecodedAudio(samples: samples, sampleRate: rate) }
        let channels = (0 ..< 2).map { side in stride(from: side, to: samples.count - 1 + side, by: 2).map { samples[$0] } }
        return DecodedAudio(samples: zip(channels[0], channels[1]).map(+), channels: channels, sampleRate: rate)
    }
}
#endif
