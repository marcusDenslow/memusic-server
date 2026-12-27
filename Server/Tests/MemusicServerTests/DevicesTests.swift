import Foundation
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// Somebody with a phone and a Mac: what's ready goes to the one that asked for it, and nothing gets stuck on one that's gone.
@Suite(.serialized) struct DevicesTests {
    typealias S = SocialTests

    private func auth() throws -> Auth {
        let config = ServerConfig.fromEnvironment(["MEMUSIC_DATA": FileManager.default.temporaryDirectory.appending(path: "devices-\(UUID().uuidString)").path])
        try config.prepare()
        return try Auth(config: config)
    }

    private func pair(_ auth: Auth, _ name: String) async throws -> (token: String, id: String) {
        let code = try await auth.newCode(urls: [], user: nil, priority: nil, days: nil).code
        let token = try await auth.pair(code: code, device: name, from: nil)
        return (token, try #require(await auth.device(token)))
    }

    @Test func aDeviceHoldsItsMusicWhileItsHeardFrom() async throws {
        let auth = try auth(), owner = await auth.owner
        let phone = try await pair(auth, "iPhone"), now = Date().timeIntervalSince1970
        #expect(await auth.pile(for: owner, device: phone.id) == (others: [], alone: true))
        let mac = try await pair(auth, "MacBook")
        #expect(phone.id != mac.id && !phone.token.contains(phone.id))
        #expect(await auth.pile(for: owner, device: mac.id) == (others: [phone.id], alone: false))
        // Quiet for days: no longer waited for. Still there, though, so the Mac isn't the only one.
        #expect(await auth.pile(for: owner, device: mac.id, now: now + Auth.quiet + 60) == (others: [], alone: false))
    }

    @Test func anyDeviceCanAddAnotherOfItsOwn() async throws {
        let auth = try auth()
        _ = try await pair(auth, "iPhone")
        let invite = try await auth.newCode(urls: [], user: "ola", priority: nil, days: 7).code
        let ola = try await auth.pair(code: invite, device: "iPhone", from: nil)
        // Ola isn't the owner, and the new device is Ola's: nobody new came.
        let people = await auth.userList().count
        let first = try await auth.ownCode(for: ola, urls: ["http://server:8484"])
        let second = try await auth.ownCode(for: ola, urls: [])
        #expect(first.urls == ["http://server:8484"] && second.code.count >= 20)
        #expect(second.expires - Date().timeIntervalSince1970 <= 600)
        // One at a time, and once each.
        await #expect(throws: HTTPError.self) { try await auth.pair(code: first.code, device: "Mac", from: nil) }
        let mac = try await auth.pair(code: second.code, device: "Mac", from: nil)
        guard case .user("ola") = await auth.caller(mac) else { Issue.record("not Ola's"); return }
        #expect(await auth.userList().count == people)
        await #expect(throws: HTTPError.self) { try await auth.pair(code: second.code, device: "Mac", from: nil) }
    }

    @Test func aCodeGoesWithTheDeviceThatAskedForIt() async throws {
        let auth = try auth()
        let phone = try await pair(auth, "iPhone")
        let code = try await auth.ownCode(for: phone.token, urls: []).code
        await auth.revoke(token: phone.token)
        await #expect(throws: HTTPError.self) { try await auth.pair(code: code, device: "Mac", from: nil) }
        await #expect(throws: HTTPError.self) { try await auth.ownCode(for: phone.token, urls: []) }
        await #expect(throws: HTTPError.self) { try await auth.ownCode(for: nil, urls: []) }
    }

    @Test func theAppInstalledAgainTakesOverAtOnce() async throws {
        let auth = try auth(), owner = await auth.owner
        let old = try await pair(auth, "iPhone")
        try await Task.sleep(for: .milliseconds(20))
        let new = try await pair(auth, "iPhone")
        #expect(await auth.pile(for: owner, device: new.id).others.isEmpty)
        #expect(await auth.pile(for: owner, device: old.id).others == [new.id])
    }

    @Test func whoeverAskedGetsIt() async throws {
        guard FFmpeg.available else { return }
        try await KeepTests.server(["Wanted", "Another", "Third"]) { w, pipeline, importer, phone, ola, _ async throws in
            let code = try await w.auth.newCode(urls: [], user: "owner", priority: nil, days: nil).code
            let mac = S.Phone(client: phone.client, token: try await w.auth.pair(code: code, device: "MacBook", from: nil))
            func ask(_ who: S.Phone, _ title: String) async throws -> String {
                let found = try #require(try await KeepTests.search(who, title).candidates.first)
                return try JoinTests.decode(Job.self, try await who.send(.post, "jobs", JobRequest(candidate: found.id))).id
            }
            func inbox(_ who: S.Phone) async throws -> [String: Bool?] {
                Dictionary(uniqueKeysWithValues: try await who.get([InboxItem].self, "inbox").map { ($0.id, $0.mine) })
            }
            let macs = try await ask(mac, "Wanted"), phones = try await ask(phone, "Another")
            // A playlist's songs too.
            let list = ImportRequest(playlist: "Mix", quality: .efficient, tracks: [ImportTrack(title: "Third", artist: "Band", album: nil, seconds: nil, isrc: nil)])
            let imported = try JoinTests.decode(ImportStatus.self, try await mac.send(.post, "imports", list)).id
            try await KeepTests.until("all three are ready") { await pipeline.inbox(for: nil).count == 3 }
            let third = try #require(await importer.detail(imported, for: nil)?.songs?.first?.job)

            #expect(try await inbox(mac) == [macs: true, third: true])
            #expect(try await inbox(phone) == [phones: true])
            #expect(try await inbox(ola).isEmpty)
            // The list of requests is still the person's.
            let listed = Dictionary(uniqueKeysWithValues: try await phone.get([Job].self, "jobs").map { ($0.id, $0.mine) })
            #expect(listed == [macs: false, third: false, phones: nil])

            // The Mac unpaired: the phone gets what it was waiting for.
            #expect(await w.auth.unpair(name: "MacBook", user: "owner") == 1)
            #expect(Set(try await inbox(phone).keys) == [macs, phones, third])
        }
    }

    /// From before the server kept track: the phone gets it as always, and a Mac leaves it alone.
    @Test func whatNobodyIsKnownToHaveAskedForIsForThePhone() async throws {
        let item = InboxItem(id: "jaaaaaaaaaa", kind: .song, title: "Old", artist: "Band", verdict: .lossless, format: nil, files: [])
        let w = try await S.world(jobs: [S.job("jaaaaaaaaaa", "owner", "Old", .ready, item: item)])
        try await S.phones(w) { phone, _, _ in
            #expect(try await phone.get([InboxItem].self, "inbox").map(\.mine) == [true])
            let code = try await w.auth.newCode(urls: [], user: "owner", priority: nil, days: nil).code
            _ = try await w.auth.pair(code: code, device: "MacBook", from: nil)
            #expect(try await phone.get([InboxItem].self, "inbox").map(\.mine) == [false])
        }
    }
}
