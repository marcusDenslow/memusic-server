import Foundation
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// Playing is for everyone on the server; copying to a phone, for an app that keeps to it (`KeepRule`), only for what
/// somebody got themselves.
@Suite(.serialized) struct KeepTests {
    typealias S = SocialTests

    /// A source of music from elsewhere: it has the songs in `files`, by title.
    actor Elsewhere: Source {
        nonisolated let id = "elsewhere"
        nonisolated let name = "Elsewhere"
        nonisolated let archivesDeliveries = true
        nonisolated let files: [URL]
        init(_ files: [URL]) { self.files = files }

        static func offer(_ file: URL) throws -> Offer {
            let title = file.deletingPathExtension().lastPathComponent
            return try Offer(candidate: Candidate(id: "e-\(title)", source: "elsewhere", kind: .song, title: title, artist: "Band", files: 1, bytes: 1000, seconds: nil,
                                                  format: "WAV", bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [],
                                                  availability: .init(freeSlot: true, queue: 0, speed: 0)), payload: file.path)
        }

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        nonisolated func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
            AsyncThrowingStream { out in
                let hits = files.filter { comparable(query).contains(comparable($0.deletingPathExtension().lastPathComponent)) }
                out.yield(SourceResults(offers: hits.compactMap { try? Self.offer($0) }, answered: hits.count))
                out.finish()
            }
        }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async {}
        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {
            let file = URL(fileURLWithPath: try offer.decode(String.self))
            try FileManager.default.copyItem(at: file, to: directory.appending(path: file.lastPathComponent))
            await report(.landed(file.lastPathComponent))
        }
    }

    /// Somebody's phone, with an app on it that only downloads what's theirs.
    struct Strict {
        let phone: S.Phone
        func send(_ method: HTTPRequest.Method, _ path: String, _ body: (any Encodable)? = nil) async throws -> TestResponse {
            var headers = JoinTests.bearer(phone.token)
            headers[.init(KeepRule.header)!] = KeepRule.own
            return try await phone.client.execute(uri: "/v1/" + path, method: method, headers: headers, body: try body.map { ByteBuffer(data: try JSONEncoder().encode($0)) })
        }
    }

    /// The owner's folder has "Mine" by Band; `elsewhere` has the songs named.
    static func server(_ elsewhere: [String] = [], jobs: [Pipeline.Record] = [],
                       _ body: @escaping @Sendable (S.World, Pipeline, Importer, S.Phone, S.Phone, S.Phone) async throws -> Void) async throws {
        let w = try await S.world(jobs: jobs) { w in
            let folder = w.mounted.appending(path: "Band - Owned")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try PlayNowTests.noise(folder.appending(path: "Mine.wav"), seconds: 2, seed: 11)
            let away = w.root.appending(path: "away")
            try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
            for (n, name) in elsewhere.enumerated() { try PlayNowTests.noise(away.appending(path: "\(name).wav"), seconds: 2, seed: UInt64(20 + n)) }
        }
        defer { try? FileManager.default.removeItem(at: w.root) }
        let sources: [any Source] = [LibrarySource(roots: w.config.libraryPaths, cache: w.config.data.appending(path: "library-index.json")),
                                     Elsewhere(elsewhere.map { w.root.appending(path: "away/\($0).wav") })]
        let searches = Searches(sources: sources), pipeline = Pipeline(config: w.config, auth: w.auth, sources: sources)
        let importer = Importer(config: w.config, auth: w.auth, searches: searches, pipeline: pipeline)
        let catalog = Catalog(config: w.config, shelf: pipeline.shelf, provenance: pipeline.provenance)
        await pipeline.start()
        await pipeline.whenReady { await w.social.getting($0) }
        let router = MemusicServer.routes(
            config: w.config, auth: w.auth, sources: sources, searches: searches, pipeline: pipeline, importer: importer,
            upgrader: Upgrader(config: w.config, auth: w.auth, searches: searches, pipeline: pipeline), catalog: catalog,
            backups: Backups(config: w.config), trash: w.trash, joins: Joins(config: w.config, auth: w.auth, notifier: nil), social: w.social)
        try await Application(router: router).test(.router) { client async throws in
            func phone(_ name: String) -> S.Phone { S.Phone(client: client, token: w.tokens[name]!) }
            try await body(w, pipeline, importer, phone("owner"), phone("Ola"), phone("Kim"))
        }
    }

    static func until(_ what: String, _ done: () async throws -> Bool) async throws {
        for _ in 0 ..< 150 {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        Issue.record("never happened: \(what)")
    }

    static func search(_ phone: S.Phone, _ query: String) async throws -> SearchResults {
        var results = try JoinTests.decode(SearchResults.self, try await phone.send(.post, "searches", SearchRequest(query: query)))
        for _ in 0 ..< 50 where !results.done {
            try await Task.sleep(for: .milliseconds(100))
            results = try await phone.get(SearchResults.self, "searches/\(results.id)")
        }
        return results
    }

    /// Another library of the owner's, behind a plugin that says what it is only once it has been reached.
    final class Shelf: Source, @unchecked Sendable {
        let id = "shelf", name = "Shelf"
        private let lock = NSLock()
        private var reached = false
        var archivesDeliveries: Bool { lock.withLock { !reached } }

        func status() async -> SourceStatus { SourceStatus(id: id, name: name, ready: true) }
        func search(_ query: String) -> AsyncThrowingStream<SourceResults, Error> {
            lock.withLock { reached = true }
            return AsyncThrowingStream { out in
                let offers = [("Here", nil), ("Found", true)].compactMap { title, keep -> Offer? in
                    var c = Candidate(id: "s-\(title)", source: "shelf", kind: .album, title: title, artist: "Band", files: 9, bytes: 1000, seconds: nil, format: "FLAC",
                                      bitDepth: 16, sampleRate: 44100, bitrate: nil, tier: 0, flags: [], availability: .init(freeSlot: true, queue: 0, speed: 0))
                    c.keep = keep
                    return try? Offer(candidate: c, payload: title)
                }
                out.yield(SourceResults(offers: offers, answered: 1))
                out.finish()
            }
        }
        func alternatives(to offer: Offer) async -> [Offer] { [] }
        func cancel(_ offer: Offer) async {}
        func fetch(_ offer: Offer, into directory: URL, report: @escaping @Sendable (FetchEvent) async -> Void) async throws {}
    }

    @Test func whatAPluginSaysIsTheOwnersIsTheirs() async throws {
        let searches = Searches(sources: [Shelf()])
        var results = await searches.start("band")
        for _ in 0 ..< 50 where !results.done {
            try await Task.sleep(for: .milliseconds(50))
            results = await searches.results(results.id) ?? results
        }
        #expect(results.candidates.count == 2)
        #expect(await searches.pick("s-Here", own: true) == nil)
        #expect(await searches.pick("s-Here") != nil)
        // It isn't there yet, and is fetched for whoever asks.
        #expect(await searches.pick("s-Found", own: true) != nil)
    }

    @Test func everythingSaysWhetherItsYoursToKeep() async throws {
        let w = try await S.world { w in
            try S.album(w.mounted.appending(path: "Band - Mounted"), ["Zero"])
            try S.album(w.config.library.appending(path: "Band - Filed"), ["One"])
            try S.album(w.ola.appending(path: "Band - Hers"), ["Two"])
        }
        _ = await w.importer.add(ImportRequest(playlist: "Mix", quality: .efficient, tracks: ["One", "Two"].map {
            ImportTrack(title: $0, artist: "Band", album: nil, seconds: 200, isrc: nil)
        }), user: "Ola")
        try await S.phones(w) { owner, ola, kim async throws in
            for phone in [owner, ola, kim] { try await phone.share(music: true) }
            @Sendable func keeps(_ phone: S.Phone) async throws -> [String: Bool?] {
                Dictionary(uniqueKeysWithValues: try await phone.albums().map { ($0.title, $0.keep) })
            }
            #expect(try await keeps(owner) == ["Mounted": true, "Filed": true, "Hers": false])
            #expect(try await keeps(ola) == ["Mounted": false, "Filed": false, "Hers": true])
            #expect(try await keeps(kim) == ["Mounted": false, "Filed": false, "Hers": false])
            for (phone, title, keep) in [(ola, "Hers", true), (ola, "Filed", false), (owner, "Hers", false)] {
                let album = try #require(try await phone.album(title))
                #expect(try await phone.tracks(album.id).map(\.keep) == [keep])
            }
            // A playlist can have both in it.
            let mix = try #require(try await ola.get([CatalogAlbum].self, "catalog/playlists").first)
            #expect(mix.keep == true)
            #expect(try await Dictionary(uniqueKeysWithValues: ola.tracks(mix.id).map { ($0.title, $0.keep) }) == ["One": false, "Two": true])

            // Asked for by name, as whoever asks has it, and in the order asked.
            let found = try JoinTests.decode([FoundSong].self, try await ola.send(.post, "catalog/find", ["Two", "Nothing", "Zero"].map {
                SongName(title: $0, artist: "Band", album: nil, seconds: 200)
            }))
            #expect(found.map(\.track?.title) == ["Two", nil, "Zero"] && found.map(\.track?.keep) == [true, nil, false])

            // The owner's to change, for everyone, and only theirs.
            #expect(try await owner.get(DownloadSetting.self, "owner/downloads") == DownloadSetting(everyone: false))
            #expect(try await ola.status(.put, "owner/downloads", DownloadSetting(everyone: true)) == .forbidden)
            #expect(try await ola.status(.get, "owner/downloads") == .forbidden)
            #expect(try await owner.status(.put, "owner/downloads", DownloadSetting(everyone: true)) == .ok)
            for phone in [owner, ola, kim] { #expect(try await keeps(phone).values.allSatisfy { $0 == true }) }
            #expect(Keeping(config: w.config).everyone)
            #expect(try await ola.get(ServerInfo.self, "info").features?.contains("keeps") == true)
        }
        #expect(ServerConfig.fromEnvironment(["MEMUSIC_DOWNLOADS": "Everyone"]).everyoneDownloads)
        #expect(!ServerConfig.fromEnvironment([:]).everyoneDownloads)
    }

    @Test func getMusicDoesntHandOverTheOwnersOwn() async throws {
        guard FFmpeg.available else { return }
        try await Self.server(["Mine"]) { w, _, _, owner, ola, _ async throws in
            let found = try await Self.search(ola, "Mine").candidates.filter { $0.kind == .song }
            #expect(Dictionary(uniqueKeysWithValues: found.map { ($0.source, $0.keep) }) == ["library": false, "elsewhere": nil])
            let theirs = try #require(found.first { $0.source == "library" }), other = try #require(found.first { $0.source == "elsewhere" })

            let strict = Strict(phone: ola)
            #expect(try await strict.send(.post, "jobs", JobRequest(candidate: theirs.id)).status == .forbidden)
            #expect(try await strict.send(.post, "jobs", JobRequest(candidate: "nothing")).status == .notFound)
            // One from elsewhere is a request like any other, and never falls back on the owner's.
            let job = try JoinTests.decode(Job.self, try await strict.send(.post, "jobs", JobRequest(candidate: other.id)))
            #expect(job.candidate.source == "elsewhere")
            #expect(!w.social.keeping.everyone)
            // Any other app carries on as it did.
            #expect(try await ola.status(.post, "jobs", JobRequest(candidate: theirs.id)) == .ok)
            // The owner's is the owner's.
            let mine = try #require(try await Self.search(owner, "Mine").candidates.first { $0.source == "library" })
            #expect(mine.keep == true)
            #expect(try await Strict(phone: owner).send(.post, "jobs", JobRequest(candidate: mine.id)).status == .ok)
            // And everyone's once the owner says so.
            #expect(try await owner.status(.put, "owner/downloads", DownloadSetting(everyone: true)) == .ok)
            let now = try #require(try await Self.search(ola, "Mine").candidates.first { $0.source == "library" })
            #expect(now.keep == true)
            #expect(try await strict.send(.post, "jobs", JobRequest(candidate: now.id)).status == .ok)
        }
    }

    /// Played out of the owner's folder, a copy waits in the listener's own streams. It isn't theirs for that.
    @Test func playingItDoesntMakeItYours() async throws {
        guard FFmpeg.available else { return }
        try await Self.server { w, pipeline, _, owner, ola, _ async throws in
            for phone in [ola, owner] {
                let song = try #require(try await Self.search(phone, "Mine").candidates.first { $0.kind == .song })
                let job = try JoinTests.decode(Job.self, try await Strict(phone: phone).send(.post, "jobs", JobRequest(candidate: song.id, stream: true)))
                try await Self.until("played") { await pipeline.job(job.id, for: nil)?.state == .delivered }
                #expect(await pipeline.job(job.id, for: nil)?.playable?.tracks.map(\.keep) == [phone.token == owner.token])
            }
            #expect(await pipeline.provenance.entries.count == 1)
            let streamed = try #require(try await ola.albums().first { $0.removable == true })
            #expect(streamed.keep == false)
            #expect(try await ola.tracks(streamed.id).map(\.keep) == [false])
            #expect(try await owner.albums().allSatisfy { $0.keep == true })
        }
    }

    @Test func anImportFindsACopyOfYourOwn() async throws {
        guard FFmpeg.available else { return }
        try await Self.server(["Mine"]) { _, pipeline, importer, _, ola, _ async throws in
            let wanted = ImportRequest(playlist: "Hers", quality: .efficient, tracks: [ImportTrack(title: "Mine", artist: "Band", album: nil, seconds: nil, isrc: nil)])
            for (strict, source) in [(true, "elsewhere"), (false, "library")] {
                let answer = strict ? try await Strict(phone: ola).send(.post, "imports", wanted) : try await ola.send(.post, "imports", wanted)
                let id = try JoinTests.decode(ImportStatus.self, answer).id
                try await Self.until("imported") { await importer.detail(id, for: nil)?.done == true }
                let job = try #require(await importer.detail(id, for: nil)?.songs?.first?.job)
                #expect(await pipeline.job(job, for: nil)?.candidate.source == source)
            }
        }
    }

    /// Two people want the same: one download for both, or one each when that's what the second one's app keeps to.
    @Test func wantingItTooGetsYouOneOfYourOwn() async throws {
        guard FFmpeg.available else { return }
        try await Self.server(["Wanted"]) { w, pipeline, _, owner, ola, kim async throws in
            for phone in [owner, ola, kim] { try await phone.share(requests: true) }
            let found = try #require(try await Self.search(ola, "Wanted").candidates.first)
            let hers = try JoinTests.decode(Job.self, try await ola.send(.post, "jobs", JobRequest(candidate: found.id)))
            for _ in 1 ... 2 { #expect(try await Strict(phone: kim).send(.put, "social/requests/\(hers.id)/vote").status == .noContent) }
            #expect(try await owner.status(.put, "social/requests/\(hers.id)/vote") == .noContent)
            try await Self.until("everyone has it") {
                let kims = try await kim.get([InboxItem].self, "inbox").count, owners = try await owner.get([InboxItem].self, "inbox").count
                return kims == 1 && owners == 1
            }
            let kims = try #require(try await kim.get([Job].self, "jobs").first), owners = try #require(try await owner.get([Job].self, "jobs").first)
            #expect(kims.from == "Ola" && kims.candidate.source == "elsewhere" && owners.candidate.source == "friends")
            #expect(try await kim.get([Job].self, "jobs").count == 1)
            // Hers and the owner's are one file; Kim's was fetched for Kim, and is filed as Kim's.
            func links(_ job: String) throws -> Int? {
                try FileManager.default.attributesOfItem(atPath: w.config.inbox.appending(path: "\(job)/Wanted.wav").path)[.referenceCount] as? Int
            }
            #expect(try links(owners.id) == links(hers.id) && links(kims.id) != nil)
            #expect(try await kim.status(.post, "inbox/\(kims.id)/delivered") == .noContent)
            #expect(S.exists(w.kim.appending(path: "Songs/Wanted.wav")))
            // Nobody can want it from Kim in turn.
            #expect(try await owner.social().requests.map(\.id) == [hers.id])
        }
    }
}
