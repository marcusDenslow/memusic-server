import Foundation
import Hummingbird
import MeMusicCore

/// A file from a phone, straight to the disk as it comes. Cut short, it's thrown away and the phone sends it again.
enum Upload {
    /// `most` bytes, leaving `spare` of the disk free.
    static func save(_ request: Request, to file: URL, most: Int64, spare: Int64) async throws {
        /// What the disk says is for the log; the phone is told it isn't its fault.
        func writing<T>(_ work: () throws -> T) throws -> T {
            do { return try work() } catch {
                log("a file that was sent couldn't be written: \(error)")
                throw Refusal(.full, "The server couldn't write the file. Is its disk full?")
            }
        }
        var bytes: Int64 = 0
        do {
            let out = try writing {
                try Data().write(to: file)
                return try FileHandle(forWritingTo: file)
            }
            defer { try? out.close() }
            var looked: Int64 = 0
            for try await chunk in request.body {
                bytes += Int64(chunk.readableBytes)
                guard bytes <= most else {
                    log("refused a file of over \(most >> 20) MB")
                    throw HTTPError(.contentTooLarge, message: "That file is too big to send.")
                }
                // Others are writing too: looked at again every 64 MB.
                if bytes - looked > 64 << 20 {
                    looked = bytes
                    guard hasRoom(at: file.deletingLastPathComponent(), sparing: spare) else { throw Refusal(.full, "The server's disk is nearly full.") }
                }
                try writing { try out.write(contentsOf: Array(chunk.readableBytesView)) }
            }
            if let whole = request.headers[.contentLength].flatMap({ Int64($0) }), whole != bytes { throw HTTPError(.requestTimeout, message: "The file didn't arrive whole.") }
        } catch {
            try? FileManager.default.removeItem(at: file)
            if error is any HTTPResponseError || error is CancellationError { throw error }
            // The phone went away half way. It tries again after a 408, and not after any other of these.
            log("a file that was being sent broke off after \(bytes >> 10) KB: \(error)")
            throw HTTPError(.requestTimeout, message: "The file didn't arrive whole.")
        }
    }
}
