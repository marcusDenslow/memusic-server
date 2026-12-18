import Foundation
import Hummingbird
import MeMusicCore

public enum MemusicServer {
    public static let version = "0.5.0"

    /// `memusic serve`: the HTTP API, the search sessions and the job loop, until the process is stopped.
    public static func run(_ config: ServerConfig, sources: [any Source]) async throws {
        try config.prepare()
        let auth = try Auth(config: config)
        let searches = Searches(sources: sources)
        let pipeline = Pipeline(config: config, auth: auth, sources: sources)
        await pipeline.start()
        let importer = Importer(config: config, auth: auth, searches: searches, pipeline: pipeline)
        await importer.start()
        let upgrader = Upgrader(config: config, auth: auth, searches: searches, pipeline: pipeline)
        await upgrader.start()
        let catalog = Catalog(config: config, shelf: pipeline.shelf)
        // Something filed (a delivery archived, a song played from search kept): in the catalogue at once.
        await pipeline.whenFiled { await catalog.invalidate() }
        let backups = Backups(config: config)
        let trash = Trash(config: config)
        // What was deleted a week ago goes for good: checked now and every hour.
        Task {
            while !Task.isCancelled {
                await trash.purge()
                try? await Task.sleep(for: .seconds(3600))
            }
        }

        if !FFmpeg.available { log("warning: ffmpeg/ffprobe not found on PATH; downloads can't be checked") }
        if sources.isEmpty { log("warning: no sources set up; searching is off (MEMUSIC_LIBRARY_PATHS, MEMUSIC_PLUGINS)") }
        for source in sources {
            let status = await source.status()
            log("source \(source.name): \(status.ready ? "ready" : "not ready")\(status.detail.map { ", \($0)" } ?? "")")
        }
        if config.reviewCode != nil { log("review code set: pairing with it works any number of times") }
        log("song check: \(SongCheck.unavailable(config).map { "off, \($0)" } ?? "on (AcoustID)")")

        let router = routes(config: config, auth: auth, sources: sources, searches: searches, pipeline: pipeline, importer: importer,
                            upgrader: upgrader, catalog: catalog, backups: backups, trash: trash)
        let app = Application(router: router, configuration: .init(address: .hostname("0.0.0.0", port: config.port),
                                                                    serverName: "memusic"))
        log("meMusic Server \(version) “\(config.name)” on port \(config.port), data in \(config.data.path), music in \(config.music.path)")
        try await app.runService()
    }

    static func routes(config: ServerConfig, auth: Auth, sources: [any Source], searches: Searches, pipeline: Pipeline,
                       importer: Importer, upgrader: Upgrader, catalog: Catalog, backups: Backups, trash: Trash) -> Router<BasicRequestContext> {
        let router = Router()

        /// Who's asking, for a route behind the token check: `viewer` filters what they see (nil = the server's
        /// command line, which sees everyone's), `user` is who new work is for.
        @Sendable func who(_ request: Request) async -> (viewer: String?, user: String) {
            if case let .user(name) = await auth.caller(request.bearer) { return (name, name) }
            return (nil, await auth.owner)
        }

        /// Whose own music joins the library in the catalogue: someone who isn't the owner, their folder
        /// (music/users/<name>); anyone, what they played from search without keeping it (music/stream/<name>).
        @Sendable func viewer(_ request: Request) async -> Catalog.Viewer {
            guard case let .user(name) = await auth.caller(request.bearer) else { return Catalog.Viewer(own: nil, streams: await auth.owner) }
            return Catalog.Viewer(own: await auth.isOwner(name) ? nil : name, streams: name)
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
            info.features = ["stream", "remove", "invite", "upgrade"]
            info.songCheck = SongCheck.unavailable(config) ?? "on"
            if case let .user(name) = await auth.caller(request.bearer) { info.owner = await auth.isOwner(name) } else { info.owner = true }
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
            return invite(try await auth.newCode(urls: config.urls, user: body.user, priority: body.priority, days: body.days),
                          days: body.days)
        }
        admin.get("devices") { _, _ -> [Auth.DeviceSummary] in await auth.list() }
        admin.delete("devices/:name") { request, context -> HTTPResponse.Status in
            await auth.unpair(name: try context.parameters.require("name"), user: request.uri.queryParameters["user"].map(String.init)) > 0
                ? .noContent : .notFound
        }
        admin.get("users") { _, _ -> [Auth.UserSummary] in await auth.userList() }
        admin.get("backups") { _, _ -> [BackupStore] in
            await backups.all().map { BackupStore(user: $0.user, stored: $0.stored, backups: $0.backups) }
        }
        admin.put("users/:name") { request, context -> HTTPResponse.Status in
            let body = try await request.decode(as: PairFor.self, context: context)
            guard let priority = body.priority else { throw HTTPError(.badRequest, message: "Say which priority.") }
            return await auth.setPriority(try context.parameters.require("name"), priority) ? .noContent : .notFound
        }

        /// An invite's link to send, when it's an invite: through the website if there is one, else this server's own
        /// page if it has an https address.
        @Sendable func invite(_ code: PairCode, days: Int?) -> PairCode {
            guard days != nil else { return code }
            var code = code
            if let site = config.siteURL {
                code.invite = PairCode.join(site: site, urls: code.publicURLs, code: code.code)
            } else if let web = code.urls.first(where: { $0.hasPrefix("https://") }) {
                code.invite = web + "/invite#" + code.code
            }
            return code
        }

        // Paired devices and the command line.
        let api = router.group("v1").add(middleware: TokenMiddleware(auth: auth))
        // The owner inviting someone from their phone: the same as `memusic pair --user NAME --days N`.
        api.post("invites") { request, context -> PairCode in
            if case let .user(name) = await auth.caller(request.bearer), !(await auth.isOwner(name)) {
                throw HTTPError(.forbidden, message: "Only the server's owner can invite people.")
            }
            let body = try await request.decode(as: InviteRequest.self, context: context)
            let user = body.user.trimmingCharacters(in: .whitespaces)
            guard !user.isEmpty else { throw HTTPError(.badRequest, message: "Give them a name.") }
            if await auth.isOwner(user) { throw HTTPError(.badRequest, message: "That's your own name. Pick theirs.") }
            let days = body.days ?? 7
            return invite(try await auth.newCode(urls: config.urls, user: user, priority: nil, days: days), days: days)
        }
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
            return await pipeline.add(found.offer, alternates: found.alternates, playlist: body.playlist, user: await who(request).user,
                                      stream: body.stream == true, keep: body.keep ?? true)
        }
        api.get("jobs") { request, _ -> [Job] in await pipeline.jobs(for: await who(request).viewer) }
        // Upgrades to lossless: albums the phone has only lossy, found and requested one at a time.
        api.post("upgrades") { request, context -> [UpgradeStatus] in
            let body = try await request.decode(as: UpgradeRequest.self, context: context)
            guard !body.albums.isEmpty else { throw HTTPError(.badRequest, message: "Pick at least one album.") }
            return await upgrader.add(body, user: await who(request).user)
        }
        api.get("upgrades") { request, _ -> [UpgradeStatus] in await upgrader.list(for: await who(request).viewer) }
        // ?key=: the phone's album id, which has slashes in it.
        api.delete("upgrades") { request, _ -> HTTPResponse.Status in
            guard let key = request.uri.queryParameters["key"].map(String.init), !key.isEmpty else {
                throw HTTPError(.badRequest, message: "Say which (?key=).")
            }
            return await upgrader.remove(key, for: await who(request).viewer) ? .noContent : .notFound
        }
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
        api.get("catalog") { request, _ -> [CatalogAlbum] in await catalog.list(for: await viewer(request)) }
        api.get("catalog/albums/:id") { request, context -> CatalogAlbumDetail in
            let id = try context.parameters.require("id")
            if let detail = await catalog.album(id, for: await viewer(request)) { return detail }
            // A playlist opens the same way as an album.
            let user = await who(request).user
            let lists = await catalog.playlists(await importer.playlists(for: user), user: user, for: await viewer(request))
            guard let detail = lists.first(where: { $0.album.id == id }) else {
                throw HTTPError(.notFound, message: "That album is no longer on the server.")
            }
            return detail
        }
        // Your playlists as the server has their songs: each imported playlist, matched against what's here.
        api.get("catalog/playlists") { request, _ -> [CatalogAlbum] in
            let user = await who(request).user
            return await catalog.playlists(await importer.playlists(for: user), user: user, for: await viewer(request)).map(\.album)
        }
        // Deleting from a phone: an album, one of your playlists, or songs. Into the trash (a week), all or nothing; what
        // a playlist would lose stays, moved to Songs, when deleting an album. `dryRun` says what it would do.
        api.post("catalog/remove") { request, context -> CatalogRemoval in
            let body = try await request.decode(as: CatalogRemoveRequest.self, context: context)
            let caller = await who(request), seeing = await viewer(request)

            // One of your playlists: only the list goes.
            if let id = body.album, let list = await importer.playlists(for: caller.user).first(where: { ServerPlaylists.id(caller.user, $0.name) == id }) {
                let songs = await catalog.playlists([list], user: caller.user, for: seeing).first?.tracks.count ?? 0
                var result = CatalogRemoval(title: list.name, songs: 0, bytes: 0, kept: songs, playlists: [], playlist: true)
                guard !body.dryRun else { return result }
                let records = await importer.takePlaylist(id, user: caller.user)
                guard !records.isEmpty else { throw HTTPError(.notFound, message: "That playlist is no longer on the server.") }
                result.undo = await trash.keep(playlist: list.name, user: caller.user, records: records)
                return result
            }

            let doomed: Catalog.Doomed
            do {
                if let id = body.album {
                    doomed = try await catalog.doomed(album: id, for: seeing)
                } else {
                    // Songs played from search are found by the ids they were offered with, through the shelf.
                    var paths: [String: String] = [:]
                    for id in body.tracks ?? [] {
                        if let url = await pipeline.shelf.file(id, for: caller.viewer) { paths[id] = url.path }
                    }
                    doomed = try await catalog.doomed(tracks: body.tracks ?? [], paths: paths, for: seeing)
                }
            } catch Catalog.RemoveError.refused(let why) {
                throw HTTPError(.forbidden, message: why)
            } catch {
                throw HTTPError(.notFound, message: "That's no longer on the server.")
            }

            // Everyone's playlists: one of the owner's songs may be in someone else's.
            var lists: [(viewer: Catalog.Viewer, wanted: [ServerPlaylists.Wanted])] = []
            for user in await importer.users() {
                lists.append((Catalog.Viewer(own: await auth.isOwner(user) ? nil : user, streams: user), await importer.playlists(for: user)))
            }
            let losses = await catalog.losses(of: Set(doomed.tracks.map(\.id)), lists: lists)
            let keep = body.keepPlaylistSongs ? Set(losses.keys) : []
            let going = doomed.tracks.filter { !keep.contains($0.id) }
            var result = CatalogRemoval(title: doomed.title, songs: going.count, bytes: going.reduce(0) { $0 + $1.bytes }, kept: keep.count,
                                        playlists: Array(Set(losses.values.joined())).sorted())
            guard !body.dryRun else { return result }
            do {
                result.undo = try await trash.throwAway(
                    title: doomed.title, user: caller.user, files: going.compactMap { doomed.paths[$0.id] },
                    keep: Dictionary(uniqueKeysWithValues: keep.compactMap { id in doomed.paths[id].map { ($0, doomed.roots[id] ?? "") } }),
                    folder: doomed.folder, roots: Set(doomed.roots.values))
            } catch {
                throw HTTPError(.internalServerError, message: "Couldn't delete it: \(error.localizedDescription)")
            }
            await catalog.invalidate()
            log("“\(doomed.title)” deleted by \(caller.user): \(going.count == 1 ? "1 song" : "\(going.count) songs") to the trash\(keep.isEmpty ? "" : ", \(keep.count) kept for playlists")")
            return result
        }
        api.post("catalog/restore/:id") { request, context -> HTTPResponse.Status in
            guard let entry = await trash.restore(try context.parameters.require("id"), user: await who(request).viewer) else {
                throw HTTPError(.notFound, message: "That's gone from the server's trash.")
            }
            if let records = entry.records { await importer.putBack(records) }
            await catalog.invalidate()
            return .noContent
        }

        // Songs played from search (the pipeline's shelf) come first: a dictionary lookup, where the catalogue may be
        // rebuilding its index.
        api.get("catalog/albums/:id/cover") { request, context -> Response in
            let id = try context.parameters.require("id")
            var url = await pipeline.shelf.cover(id, for: await who(request).viewer)
            if url == nil { url = await catalog.cover(id, for: await viewer(request)) }
            guard let url else { throw HTTPError(.notFound, message: "That album has no cover.") }
            return try await serve(url, request: request, context: context)
        }
        // A song's embedded picture: for albums and folders without a cover image of their own.
        api.get("catalog/tracks/:id/cover") { request, context -> Response in
            let id = try context.parameters.require("id")
            var picture = await pipeline.shelf.picture(id, for: await who(request).viewer)
            if picture == nil { picture = await catalog.picture(id, for: await viewer(request)) }
            guard let data = picture else { throw HTTPError(.notFound, message: "That song has no picture.") }
            var headers = HTTPFields()
            headers[.contentType] = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
            headers[.contentLength] = String(data.count)
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }
        api.get("catalog/tracks/:id") { request, context -> Response in
            let id = try context.parameters.require("id")
            var url = await pipeline.shelf.file(id, for: await who(request).viewer)
            if url == nil { url = await catalog.file(id, for: await viewer(request)) }
            guard let url else { throw HTTPError(.notFound, message: "That song is no longer on the server.") }
            return try await serve(url, request: request, context: context)
        }

        // Notifications: the caller's own ntfy topic.
        api.get("me/notify") { request, _ -> NotifySettings in
            NotifySettings(ntfy: await auth.ntfy(await who(request).user))
        }
        api.put("me/notify") { request, context -> HTTPResponse.Status in
            let body = try await request.decode(as: NotifySettings.self, context: context)
            let url = body.ntfy?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url, !url.isEmpty {
                guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme ?? ""), parsed.host != nil,
                      parsed.path.count > 1 else {
                    throw HTTPError(.badRequest, message: "That isn't an ntfy topic address, like https://ntfy.sh/your-topic.")
                }
                await auth.setNtfy(await who(request).user, url)
            } else {
                await auth.setNtfy(await who(request).user, nil)
            }
            return .noContent
        }
        api.post("me/notify/test") { request, _ -> HTTPResponse.Status in
            do {
                try await pipeline.testNotification(user: await who(request).user)
            } catch Notifier.NotifyError.noTopic {
                throw HTTPError(.conflict, message: "Notifications aren't set up for you on this server.")
            } catch {
                throw HTTPError(.badGateway, message: "ntfy didn't take it. Check the topic address.")
            }
            return .noContent
        }

        // Backups: each phone's files, kept once per user however many backups have them.
        api.get("backups") { request, _ -> [BackupSummary] in await backups.list(await who(request).user) }
        api.get("backups/:id") { request, context -> BackupManifest in
            guard let manifest = await backups.manifest(await who(request).user, id: try context.parameters.require("id")) else {
                throw HTTPError(.notFound, message: "No such backup.")
            }
            return manifest
        }
        api.put("backups/:id") { request, context -> HTTPResponse.Status in
            let id = try context.parameters.require("id")
            guard Backups.validID(id) else { throw HTTPError(.badRequest, message: "That isn't a backup id.") }
            // Thousands of songs make a manifest of a megabyte or two; well under this.
            let body = try await request.body.collect(upTo: 64 << 20)
            guard var manifest = try? JSONDecoder().decode(BackupManifest.self, from: Data(buffer: body)) else {
                throw HTTPError(.badRequest, message: "That backup didn't read right.")
            }
            manifest.id = id
            let missing = try await backups.save(await who(request).user, manifest)
            guard missing.isEmpty else {
                throw HTTPError(.conflict, message: missing.count == 1 ? "A file of this backup hasn't arrived. Send it first."
                    : "\(missing.count) files of this backup haven't arrived. Send them first.")
            }
            return .noContent
        }
        api.delete("backups/:id") { request, context -> HTTPResponse.Status in
            await backups.delete(await who(request).user, id: try context.parameters.require("id")) ? .noContent : .notFound
        }
        api.post("backups/missing") { request, context -> BackupHashes in
            let body = try await request.body.collect(upTo: 16 << 20)
            guard let asked = try? JSONDecoder().decode(BackupHashes.self, from: Data(buffer: body)) else {
                throw HTTPError(.badRequest, message: "That list didn't read right.")
            }
            return BackupHashes(hashes: await backups.missing(await who(request).user, asked.hashes))
        }
        // One file, streamed to disk as it comes and hashed on the way: it's kept only if it matches its name.
        api.put("backups/blobs/:hash") { request, context -> HTTPResponse.Status in
            let hash = try context.parameters.require("hash")
            guard BackupHashes.valid(hash) else { throw HTTPError(.badRequest, message: "That isn't a file's hash.") }
            let user = await who(request).user
            let temp = try await backups.incoming(user)
            guard FileManager.default.createFile(atPath: temp.path, contents: nil),
                  let out = try? FileHandle(forWritingTo: temp) else {
                throw HTTPError(.init(code: 507, reasonPhrase: "Insufficient Storage"), message: "The server couldn't write the file.")
            }
            var sha = SHA256Hasher()
            do {
                for try await chunk in request.body {
                    let bytes = Array(chunk.readableBytesView)
                    sha.update(bytes)
                    try out.write(contentsOf: bytes)
                }
                try out.close()
            } catch {
                try? out.close()
                try? FileManager.default.removeItem(at: temp)
                throw HTTPError(.init(code: 507, reasonPhrase: "Insufficient Storage"), message: "The server couldn't write the file. Is its disk full?")
            }
            guard sha.finish() == hash else {
                try? FileManager.default.removeItem(at: temp)
                throw HTTPError(.unprocessableContent, message: "The file arrived damaged. Try again.")
            }
            try await backups.accept(user, temp: temp, hash: hash)
            return .noContent
        }
        api.get("backups/blobs/:hash") { request, context -> Response in
            guard let url = await backups.blob(await who(request).user, try context.parameters.require("hash")) else {
                throw HTTPError(.notFound, message: "That file isn't in your backups.")
            }
            return try await serve(url, request: request, context: context, type: "application/octet-stream")
        }
        return router
    }

    /// A file, honouring `Range` so an interrupted download can resume where it stopped.
    static func serve(_ url: URL, request: Request, context: BasicRequestContext, type: String? = nil) async throws -> Response {
        let size = Int((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.intValue ?? 0)
        guard size > 0 else { throw HTTPError(.notFound, message: "No such file.") }
        let io = FileIO()
        var headers = HTTPFields()
        headers[.acceptRanges] = "bytes"
        headers[.contentType] = type ?? mimeType(url.pathExtension)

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
extension CatalogRemoval: @retroactive ResponseEncodable {}
extension BackupSummary: @retroactive ResponseEncodable {}
extension BackupManifest: @retroactive ResponseEncodable {}
extension BackupHashes: @retroactive ResponseEncodable {}
extension NotifySettings: @retroactive ResponseEncodable {}

/// `GET /v1/admin/backups`: one user's backups and the space they take.
public struct BackupStore: Codable, Sendable, ResponseEncodable {
    public var user: String
    public var stored: Int64
    public var backups: [BackupSummary]
}

/// GET v1/flags: features the server owner switched off.
struct FeatureFlags: Codable, Sendable, ResponseEncodable {
    var flags: [String: Bool]
}
