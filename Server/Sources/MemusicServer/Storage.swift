import Foundation

/// Whether something couldn't be written while a request was being answered: a phone isn't told it worked then.
final class Unsaved: @unchecked Sendable {
    @TaskLocal static var now: Unsaved?
    private let lock = NSLock()
    private var marked = false

    func mark() { lock.withLock { marked = true } }
    var any: Bool { lock.withLock { marked } }
}

/// A Codable value kept in one JSON file, written atomically.
struct JSONFile<Value: Codable> {
    let url: URL
    /// Holds what signs somebody in: only the server's own account may read it.
    var secret = false

    struct Unreadable: LocalizedError {
        let name: String, why: Error
        var errorDescription: String? { "\(name) can't be read. Put back a copy of it, or take it away to start without. (\(why))" }
    }

    /// nil when there's no file. One that's there and can't be read is an error: it isn't empty.
    func read() throws -> Value? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do { return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url)) } catch { throw Unreadable(name: url.lastPathComponent, why: error) }
    }

    /// The same, for what the server can do without: a file that can't be read is moved aside, so the next save doesn't
    /// write over it.
    func load() -> Value? {
        do { return try read() } catch {
            let aside = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: aside)
            log("\(url.lastPathComponent) couldn't be read, so it starts empty; it's kept as \(aside.lastPathComponent): \(error)")
            return nil
        }
    }

    func save(_ value: Value) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(value).write(to: url, options: .atomic)
            if secret { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        } catch {
            log("\(url.lastPathComponent) couldn't be saved: \(error)")
            Unsaved.now?.mark()
        }
    }
}

/// Whether the disk a folder is on has more than this much left. One that can't say is taken to.
func hasRoom(at folder: URL, sparing bytes: Int64) -> Bool {
    ((try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize] as? Int64) ?? .max > bytes
}

/// One line to stdout, which is where `docker logs` looks.
func log(_ text: String) {
    let stamp = Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().time(includingFractionalSeconds: false))
    // Straight to the file descriptor: no buffer to flush, and nothing shared to race on.
    FileHandle.standardOutput.write(Data("\(stamp) \(text)\n".utf8))
}

/// A random string from an unambiguous alphabet.
func randomToken(_ length: Int = 40) -> String {
    let alphabet = Array("abcdefghijkmnopqrstuvwxyz23456789")
    var rng = SystemRandomNumberGenerator()
    return String((0 ..< length).map { _ in alphabet.randomElement(using: &rng)! })
}

/// File and folder names that are safe everywhere: no slashes or colons, trimmed.
func fileSafe(_ name: String) -> String {
    let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "/", with: "-")
        .replacingOccurrences(of: ":", with: "-")
    return cleaned.isEmpty ? "Untitled" : String(cleaned.prefix(120))
}
