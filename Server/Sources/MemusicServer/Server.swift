import Foundation
import Hummingbird
import MeMusicCore

public enum MemusicServer {
    public static let version = "0.1.0"

    /// `memusic serve`: the HTTP API, the search sessions and the job loop, until the process is stopped.
    public static func run(_ config: ServerConfig, sources: [any Source]) async throws {
        try config.prepare()
        let auth = try Auth(config: config)
        let searches = Searches(sources: sources)
        let pipeline = Pipeline(config: config, auth: auth, sources: sources)
        await pipeline.start()
        let importer = Importer(config: config, auth: auth, searches: searches, pipeline: pipeline)
        await importer.start()
        let catalog = Catalog(config: config)

        if !FFmpeg.available { log("warning: ffmpeg/ffprobe not found on PATH; downloads can't be checked") }
        if sources.isEmpty { log("warning: no sources set up; searching is off (MEMUSIC_LIBRARY_PATHS, SLSKD_API_KEY)") }
        for source in sources {
            let status = await source.status()
            log("source \(source.name): \(status.ready ? "ready" : "not ready")\(status.detail.map { ", \($0)" } ?? "")")
        }
        if config.reviewCode != nil { log("review code set: pairing with it works any number of times") }

        let router = routes(config: config, auth: auth, sources: sources, searches: searches, pipeline: pipeline, importer: importer,
                            catalog: catalog)
        let app = Application(router: router, configuration: .init(address: .hostname("0.0.0.0", port: config.port),
                                                                    serverName: "memusic"))
        log("meMusic Server \(version) “\(config.name)” on port \(config.port), data in \(config.data.path), music in \(config.music.path)")
        try await app.runService()
    }

    static func routes(config: ServerConfig, auth: Auth, sources: [any Source], searches: Searches, pipeline: Pipeline,
                       importer: Importer, catalog: Catalog) -> Router<BasicRequestContext> {
        let router = Router()

        /// Who's asking, for a route behind the token check: `viewer` filters what they see (nil = the server's
        /// command line, which sees everyone's), `user` is who new work is for.
        @Sendable func who(_ request: Request) async -> (viewer: String?, user: String) {
            if case let .user(name) = await auth.caller(request.bearer) { return (name, name) }
            return (nil, await auth.owner)
        }

        // Open: enough to check an address before pairing, and pairing itself.
        router.get("v1/info") { request, _ -> ServerInfo in
            // Without a token, only enough to tell the address is right: which sources it has is for paired callers.
            if case .nobody = await auth.caller(request.bearer) { return ServerInfo(name: config.name, version: version, sources: []) }
            var info = ServerInfo(name: config.name, version: version, sources: sources.map(\.id))
            var status: [SourceStatus] = []
            for source in sources { status.append(await source.status()) }
            info.status = status
            info.spotifyClientID = config.spotifyClientID
            return info
        }
        router.get("invite") { _, _ -> Response in InvitePage.response(config: config) }
        router.post("v1/pair") { request, context -> PairResponse in
            let body = try await request.decode(as: PairRequest.self, context: context)
            // Behind a reverse proxy the caller's address comes in X-Real-IP; it's only used for the log.
            let address = request.headers.first { $0.name.canonicalName == "x-real-ip" }?.value
            let token = try await auth.pair(code: body.code.trimmingCharacters(in: .whitespaces), device: body.device, from: address)
            return PairResponse(token: token, name: config.name)
        }

        // The command line on the server itself.
        let admin = router.group("v1/admin").add(middleware: TokenMiddleware(auth: auth, adminOnly: true))
        admin.post("pair") { request, context -> PairCode in
            // Older command lines send {}; a missing user means the owner.
            let body = (try? await request.decode(as: PairFor.self, context: context)) ?? PairFor()
            return try await auth.newCode(urls: config.urls, user: body.user, priority: body.priority, days: body.days)
        }
        admin.get("devices") { _, _ -> [Auth.DeviceSummary] in await auth.list() }
        admin.delete("devices/:name") { request, context -> HTTPResponse.Status in
            await auth.unpair(name: try context.parameters.require("name"), user: request.uri.queryParameters["user"].map(String.init)) > 0
                ? .noContent : .notFound
        }
        admin.get("users") { _, _ -> [Auth.UserSummary] in await auth.userList() }
        admin.put("users/:name") { request, context -> HTTPResponse.Status in
            let body = try await request.decode(as: PairFor.self, context: context)
            guard let priority = body.priority else { throw HTTPError(.badRequest, message: "Say which priority.") }
            return await auth.setPriority(try context.parameters.require("name"), priority) ? .noContent : .notFound
        }

        // Paired devices and the command line.
        let api = router.group("v1").add(middleware: TokenMiddleware(auth: auth))
        api.post("searches") { request, context -> SearchResults in
            let body = try await request.decode(as: SearchRequest.self, context: context)
            let query = body.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw HTTPError(.badRequest, message: "Type something to search for.") }
            let user = await who(request).user
            await auth.count(user, .search)
            // A person waiting: their place in the sources' queues comes from their priority.
            return await Requester.$current.withValue(await auth.requester(user, background: false)) {
                await searches.start(query)
            }
        }
        api.get("searches/:id") { _, context -> SearchResults in
            guard let results = await searches.results(try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "That search has expired. Search again.")
            }
            return results
        }
        api.post("jobs") { request, context -> Job in
            let body = try await request.decode(as: JobRequest.self, context: context)
            guard let found = await searches.pick(body.candidate) else {
                throw HTTPError(.notFound, message: "That result has expired. Search again.")
            }
            return await pipeline.add(found.offer, alternates: found.alternates, playlist: body.playlist, user: await who(request).user)
        }
        api.get("jobs") { request, _ -> [Job] in await pipeline.jobs(for: await who(request).viewer) }
        // Kill switches: data/flags.json, e.g. {"nav-autohide": false}, turns that change off in every paired app until
        // the entry is removed. Read each time, so editing the file is enough.
        api.get("flags") { _, _ -> FeatureFlags in
            let file = config.data.appending(path: "flags.json")
            let flags = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Bool].self, from: $0) }
            return FeatureFlags(flags: flags ?? [:])
        }
        api.post("imports") { request, context -> ImportStatus in
            let body = try await request.decode(as: ImportRequest.self, context: context)
            guard !body.tracks.isEmpty else { throw HTTPError(.badRequest, message: "That playlist is empty.") }
            return await importer.add(body, user: await who(request).user)
        }
        api.get("imports") { request, _ -> [ImportStatus] in await importer.list(for: await who(request).viewer) }
        api.post("imports/:id/retry") { request, context -> ImportStatus in
            guard let status = await importer.retry(try context.parameters.require("id"), for: await who(request).viewer) else {
                throw HTTPError(.conflict, message: "That import is still running.")
            }
            return status
        }
        api.delete("imports/:id") { request, context -> HTTPResponse.Status in
            let id = try context.parameters.require("id"), viewer = await who(request).viewer
            guard await importer.remove(id, for: viewer) else { return .notFound }
            await pipeline.removeImport(id, for: viewer)
            return .noContent
        }
        api.get("imports/:id") { request, context -> ImportStatus in
            guard let status = await importer.detail(try context.parameters.require("id"), for: await who(request).viewer) else {
                throw HTTPError(.notFound, message: "No such import.")
            }
            return status
        }
        api.get("jobs/:id") { request, context -> Job in
            guard let job = await pipeline.job(try context.parameters.require("id"), for: await who(request).viewer) else {
                throw HTTPError(.notFound, message: "No such request.")
            }
            return job
        }
        api.delete("jobs/:id") { request, context -> HTTPResponse.Status in
            await pipeline.cancel(try context.parameters.require("id"), for: await who(request).viewer) ? .noContent : .notFound
        }
        api.get("inbox") { request, _ -> [InboxItem] in await pipeline.inbox(for: await who(request).viewer) }
        api.post("inbox/:id/delivered") { request, context -> HTTPResponse.Status in
            await pipeline.delivered(try context.parameters.require("id"), for: await who(request).viewer) ? .noContent : .notFound
        }
        api.delete("inbox/:id") { request, context -> HTTPResponse.Status in
            await pipeline.cancel(try context.parameters.require("id"), for: await who(request).viewer) ? .noContent : .notFound
        }
        api.get("files/:id") { request, context -> Response in
            guard let url = await pipeline.filePath(try context.parameters.require("id"), for: await who(request).viewer) else {
                throw HTTPError(.notFound, message: "No such file.")
            }
            return try await serve(url, request: request, context: context)
        }
        // The server's whole collection, to play on the phone without keeping it there.
        api.get("catalog") { _, _ -> [CatalogAlbum] in await catalog.list() }
        api.get("catalog/albums/:id") { _, context -> CatalogAlbumDetail in
            guard let detail = await catalog.album(try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "That album is no longer on the server.")
            }
            return detail
        }
        api.get("catalog/albums/:id/cover") { request, context -> Response in
            guard let url = await catalog.cover(try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "That album has no cover.")
            }
            return try await serve(url, request: request, context: context)
        }
        api.get("catalog/tracks/:id") { request, context -> Response in
            guard let url = await catalog.file(try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "That song is no longer on the server.")
            }
            return try await serve(url, request: request, context: context)
        }
        return router
    }

    /// A file, honouring `Range` so an interrupted download can resume where it stopped.
    static func serve(_ url: URL, request: Request, context: BasicRequestContext) async throws -> Response {
        let size = Int((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.intValue ?? 0)
        guard size > 0 else { throw HTTPError(.notFound, message: "No such file.") }
        let io = FileIO()
        var headers = HTTPFields()
        headers[.acceptRanges] = "bytes"
        headers[.contentType] = mimeType(url.pathExtension)

        if let range = request.headers[.range].flatMap({ byteRange($0, size: size) }) {
            headers[.contentRange] = "bytes \(range.lowerBound)-\(range.upperBound)/\(size)"
            headers[.contentLength] = String(range.count)
            let body = try await io.loadFile(path: url.path, range: range, context: context)
            return Response(status: .partialContent, headers: headers, body: body)
        }
        headers[.contentLength] = String(size)
        return Response(status: .ok, headers: headers, body: try await io.loadFile(path: url.path, context: context))
    }

    /// "bytes=100-", "bytes=100-199", "bytes=-500" → a range inside the file; nil if it can't be satisfied.
    static func byteRange(_ header: String, size: Int) -> ClosedRange<Int>? {
        guard header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let spec = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard spec.count == 2 else { return nil }
        let start = Int(spec[0].trimmingCharacters(in: .whitespaces)), end = Int(spec[1].trimmingCharacters(in: .whitespaces))
        switch (start, end) {
        case let (s?, e?) where s <= e && s < size: return s ... min(e, size - 1)
        case let (s?, nil) where s < size: return s ... size - 1
        case let (nil, n?) where n > 0: return max(0, size - n) ... size - 1
        default: return nil
        }
    }

    static func mimeType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "flac": "audio/flac"
        case "mp3": "audio/mpeg"
        case "m4a", "aac": "audio/mp4"
        case "wav": "audio/wav"
        case "aif", "aiff": "audio/aiff"
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        default: "application/octet-stream"
        }
    }
}

/// `POST /v1/admin/pair` and `PUT /v1/admin/users/{name}`: which user a code is for (nil = the owner), and a
/// priority to give them.
struct PairFor: Codable {
    var user: String?
    var priority: Int?
    /// An invite link lasting this many days instead of a 10-minute code.
    var days: Int?
}

extension ServerInfo: @retroactive ResponseEncodable {}
extension PairResponse: @retroactive ResponseEncodable {}
extension PairCode: @retroactive ResponseEncodable {}
extension SearchResults: @retroactive ResponseEncodable {}
extension Job: @retroactive ResponseEncodable {}
extension InboxItem: @retroactive ResponseEncodable {}
extension ImportStatus: @retroactive ResponseEncodable {}
extension CatalogAlbumDetail: @retroactive ResponseEncodable {}

/// GET v1/flags: features the server owner switched off.
struct FeatureFlags: Codable, Sendable, ResponseEncodable {
    var flags: [String: Bool]
}
