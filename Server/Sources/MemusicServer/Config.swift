import Foundation

/// Where everything lives and which source plugins to use. Read from environment variables (what Docker passes),
/// falling back to defaults that suit a plain install. Every path is created on start.
///
///     MEMUSIC_DATA          tokens, jobs, the server's own token          /config in Docker
///     MEMUSIC_MUSIC         inbox/ (checked, waiting for the phone)       /music in Docker
///                           library/ (delivered, archived)
///     MEMUSIC_INCOMING      where plugins may put downloads in progress   default <music>/incoming
///     MEMUSIC_PORT          8484
///     MEMUSIC_NAME          shown on the phone ("LFS")
///     MEMUSIC_URLS          comma-separated addresses the phone may use: "http://100.64.0.1:8484,http://192.168.68.100:8484"
///     MEMUSIC_LIBRARY_PATHS comma-separated folders of music you already have (the library source)
///     MEMUSIC_NTFY_URL      the owner's notifications, an ntfy topic (https://ntfy.sh/<topic>); each user can set
///                           their own from the app
///     MEMUSIC_REVIEW_CODE   a pairing code that never expires, for a demo server (App Review); leave unset otherwise
///     MEMUSIC_SITE_URL      the meMusic website ("https://memusic.example"): invites go through its join page, which
///                           opens the app or offers the App Store. Unset: invites use this server's own page
///     MEMUSIC_SOURCE_URL    where the code this server runs can be downloaded, shown to everyone who uses it. Changed the
///                           server? Point it at your version: the AGPL asks for that. Unset: the original's address
///     MEMUSIC_PLUGINS       source plugins, comma-separated <id>=<url>: "bandcamp=http://memusic-bandcamp:8485"
///     MEMUSIC_PLUGIN_<ID>   the same, one per variable (what a plugin's compose file sets): MEMUSIC_PLUGIN_BANDCAMP=http://…
///     MEMUSIC_PLUGIN_KEY    shared with the plugins; every call to them carries it
///     MEMUSIC_ACOUSTID_KEY  your AcoustID API key (acoustid.org/api-key): checks each downloaded song is the song it
///                           says it is, by its sound (SongCheck). Needed from 2027; unset = no song check then
///     MEMUSIC_ACOUSTID_APP  the application's AcoustID key, when it isn't built in (SongCheck.builtInAppKey)
///     MEMUSIC_JOIN          may a phone on the server's own Wi-Fi make itself a user (Joins)? off (default), ask (the
///                           owner lets each one in), open (in at once; only with MEMUSIC_PUBLIC=1, else it's ask)
///     MEMUSIC_JOIN_PRIORITY the priority people who joined get: -1 (the owner has 10, invited people 0)
///     MEMUSIC_DOWNLOADS     everyone = whoever is on the server may copy all of it to their phone; own (default) = only what
///                           they got themselves, in apps that keep to that. The owner's phone can change it
///     MEMUSIC_SPARE_GB      always kept free on the disk with the music (Space): with only that left, new downloads wait for
///                           room. 10 (default), and never more than a tenth of a small disk
///     MEMUSIC_PUBLIC        how the internet reaches it, setup.sh's answer: 1 = it doesn't (only the Wi-Fi and
///                           Tailscale), 2 Cloudflare Tunnel, 3 Caddy, 4 Tailscale Funnel, 5 another reverse proxy
public struct ServerConfig: Sendable {
    public var data: URL
    public var music: URL
    public var incoming: URL
    public var port: Int
    public var name: String
    public var urls: [String]
    /// Source plugins: id and where to reach it.
    public var plugins: [(id: String, url: URL)]
    public var pluginKey: String?
    public var libraryPaths: [URL]
    public var reviewCode: String?
    /// MEMUSIC_SPOTIFY_CLIENT_ID: the owner's Spotify app, handed to paired phones for importing playlists.
    public var spotifyClientID: String?
    /// MEMUSIC_NTFY_URL: where the owner's "ready" and "failed" notifications go, until set from the app.
    public var ntfyURL: String?
    /// MEMUSIC_SITE_URL: the meMusic website, for invite links.
    public var siteURL: String?
    /// MEMUSIC_SOURCE_URL: where this server's code is.
    public var sourceURL: String = ServerConfig.originalSource
    /// The application's AcoustID key (built in, or MEMUSIC_ACOUSTID_APP) and the owner's own (MEMUSIC_ACOUSTID_KEY).
    public var acoustIDApp: String?
    public var acoustIDUser: String?
    /// MEMUSIC_ACOUSTID_URL: AcoustID's lookup address, for a mirror or a test; normally unset.
    public var acoustIDURL: URL?
    /// MEMUSIC_JOIN, as set. `joinMode` is what it comes to.
    public var join: JoinMode = .off
    /// MEMUSIC_JOIN_PRIORITY.
    public var joinPriority: Int = -1
    /// MEMUSIC_PUBLIC: "1" when nothing from the internet reaches the server; nil on a plain install that never ran
    /// setup.sh.
    public var exposure: String?
    /// MEMUSIC_DOWNLOADS=everyone (`Keeping`).
    public var everyoneDownloads = false
    /// MEMUSIC_SPARE_GB, in bytes (`Space`).
    public var spare: Int64 = 10_000_000_000
    /// MEMUSIC_AHEAD_GB, in bytes: how much of somebody's playlists may wait for their phone. 0: as much as there is.
    public var ahead: Int64 = 10_000_000_000

    public enum JoinMode: String, Sendable { case off, ask, open }

    /// The unchanged server's code.
    public static let originalSource = "https://github.com/marcusDenslow/memusic-server"

    /// Open joining only where nothing from the internet can reach the server: anywhere else, the owner asks first.
    public var joinMode: JoinMode { effective(join) }

    /// What a chosen mode comes to on this server.
    public func effective(_ chosen: JoinMode) -> JoinMode { chosen == .open && !openAllowed ? .ask : chosen }

    /// MEMUSIC_PUBLIC=1: nothing from the internet reaches the server.
    public var openAllowed: Bool { exposure == "1" }

    public var inbox: URL { music.appending(path: "inbox") }
    public var library: URL { music.appending(path: "library") }
    /// What friends have lent each other (`Lending`).
    public var lent: URL { music.appending(path: "lent") }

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
            plugins: plugins(env),
            pluginKey: env["MEMUSIC_PLUGIN_KEY"].flatMap { $0.isEmpty ? nil : $0 },
            libraryPaths: (env["MEMUSIC_LIBRARY_PATHS"] ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) },
            reviewCode: env["MEMUSIC_REVIEW_CODE"].flatMap { $0.count == 6 && $0.allSatisfy(\.isNumber) ? $0 : nil },
            spotifyClientID: env["MEMUSIC_SPOTIFY_CLIENT_ID"].flatMap { $0.isEmpty ? nil : $0 },
            ntfyURL: env["MEMUSIC_NTFY_URL"].flatMap { $0.hasPrefix("http") ? $0 : nil },
            siteURL: env["MEMUSIC_SITE_URL"].flatMap { $0.hasPrefix("https://") ? $0 : nil },
            sourceURL: env["MEMUSIC_SOURCE_URL"].map { $0.trimmingCharacters(in: .whitespaces) }
                .flatMap { $0.hasPrefix("https://") || $0.hasPrefix("http://") ? $0 : nil } ?? originalSource,
            acoustIDApp: (env["MEMUSIC_ACOUSTID_APP"].flatMap { $0.isEmpty ? nil : $0 } ?? SongCheck.builtInAppKey)
                .trimmingCharacters(in: .whitespaces).nilIfEmpty,
            acoustIDUser: env["MEMUSIC_ACOUSTID_KEY"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty,
            acoustIDURL: env["MEMUSIC_ACOUSTID_URL"].flatMap { $0.hasPrefix("http") ? URL(string: $0) : nil },
            join: env["MEMUSIC_JOIN"].flatMap { JoinMode(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) } ?? .off,
            joinPriority: env["MEMUSIC_JOIN_PRIORITY"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? -1,
            exposure: env["MEMUSIC_PUBLIC"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty,
            everyoneDownloads: env["MEMUSIC_DOWNLOADS"]?.trimmingCharacters(in: .whitespaces).lowercased() == "everyone",
            spare: env["MEMUSIC_SPARE_GB"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.flatMap { (0 ... 1_000_000).contains($0) ? Int64($0 * 1e9) : nil } ?? 10_000_000_000,
            ahead: env["MEMUSIC_AHEAD_GB"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.flatMap { (0 ... 1_000_000).contains($0) ? Int64($0 * 1e9) : nil } ?? 10_000_000_000
        )
    }

    /// MEMUSIC_PLUGINS ("id=url,id=url") and MEMUSIC_PLUGIN_<ID>=url, one entry per id, sorted so the order is stable.
    static func plugins(_ env: [String: String]) -> [(id: String, url: URL)] {
        var found: [String: URL] = [:]
        for entry in (env["MEMUSIC_PLUGINS"] ?? "").split(separator: ",") {
            let parts = entry.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, !parts[0].isEmpty, let url = URL(string: parts[1]), url.scheme != nil { found[parts[0].lowercased()] = url }
        }
        for (name, value) in env where name.hasPrefix("MEMUSIC_PLUGIN_") && name != "MEMUSIC_PLUGIN_KEY" {
            let id = name.dropFirst("MEMUSIC_PLUGIN_".count).lowercased()
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            if !id.isEmpty, !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme != nil { found[id] = url }
        }
        return found.sorted { $0.key < $1.key }.map { (id: $0.key, url: $0.value) }
    }

    func prepare() throws {
        for dir in [data, music, inbox, library, incoming] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
