import Foundation

/// Where everything lives and how to reach slskd. Read from environment variables (what Docker passes), falling
/// back to defaults that suit a plain install. Every path is created on start.
///
///     MEMUSIC_DATA          tokens, jobs, the server's own token          /config in Docker
///     MEMUSIC_MUSIC         inbox/ (checked, waiting for the phone)       /music in Docker
///                           library/ (delivered, archived)
///     MEMUSIC_INCOMING      where slskd saves downloads                   default <music>/incoming
///     MEMUSIC_PORT          8484
///     MEMUSIC_NAME          shown on the phone ("LFS")
///     MEMUSIC_URLS          comma-separated addresses the phone may use: "http://100.64.0.1:8484,http://192.168.68.100:8484"
///     MEMUSIC_LIBRARY_PATHS comma-separated folders of music you already have (the library source)
///     MEMUSIC_REVIEW_CODE   a pairing code that never expires, for a demo server (App Review); leave unset otherwise
///     SLSKD_API_KEY         the soulseek source: the key slskd was started with
///     SLSKD_URL             and where slskd is (default http://slskd:5030, its name in compose.yml)
public struct ServerConfig: Sendable {
    public var data: URL
    public var music: URL
    public var incoming: URL
    public var port: Int
    public var name: String
    public var urls: [String]
    public var slskdURL: URL?
    public var slskdKey: String?
    public var libraryPaths: [URL]
    public var reviewCode: String?
    /// MEMUSIC_SPOTIFY_CLIENT_ID: the owner's Spotify app, handed to paired phones for importing playlists.
    public var spotifyClientID: String?

    public var inbox: URL { music.appending(path: "inbox") }
    public var library: URL { music.appending(path: "library") }

    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> ServerConfig {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let data = env["MEMUSIC_DATA"].map { URL(fileURLWithPath: $0) } ?? home.appending(path: ".local/share/memusic")
        let music = env["MEMUSIC_MUSIC"].map { URL(fileURLWithPath: $0) } ?? data.appending(path: "music")
        let port = env["MEMUSIC_PORT"].flatMap(Int.init) ?? 8484
        let host = ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? "meMusic Server"
        return ServerConfig(
            data: data,
            music: music,
            incoming: env["MEMUSIC_INCOMING"].map { URL(fileURLWithPath: $0) } ?? music.appending(path: "incoming"),
            port: port,
            name: env["MEMUSIC_NAME"].flatMap { $0.isEmpty ? nil : $0 } ?? host,
            urls: (env["MEMUSIC_URLS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
            slskdURL: env["SLSKD_URL"].flatMap { $0.isEmpty ? nil : URL(string: $0) } ?? URL(string: "http://slskd:5030"),
            slskdKey: env["SLSKD_API_KEY"].flatMap { $0.isEmpty ? nil : $0 },
            libraryPaths: (env["MEMUSIC_LIBRARY_PATHS"] ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) },
            reviewCode: env["MEMUSIC_REVIEW_CODE"].flatMap { $0.count == 6 && $0.allSatisfy(\.isNumber) ? $0 : nil },
            spotifyClientID: env["MEMUSIC_SPOTIFY_CLIENT_ID"].flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    func prepare() throws {
        for dir in [data, music, inbox, library, incoming] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

/// A Codable value kept in one JSON file, written atomically.
struct JSONFile<Value: Codable> {
    let url: URL

    func load() -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    func save(_ value: Value) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }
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
