import Foundation
import Hummingbird
import HummingbirdTesting
@testable import MemusicServer
import MeMusicCore
import Testing

/// What somebody who means harm tried against a server of their own, and no longer gets: a friend having the server post
/// to addresses only it can reach, and a stranger keeping every invite from working.
@Suite struct HostileTests {
    @Test func aFriendsNotificationsOnlyGoOutToTheInternet() async throws {
        let s = try JoinTests.server(JoinTests.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let owner = try await OwnerTests.ownerPhone(s), friend = try await OwnerTests.invited(s, "Ola")
        try await JoinTests.app(s).test(.router) { client async throws in
            func set(_ address: String, _ token: String) async throws -> HTTPResponse.Status {
                try await client.execute(uri: "/v1/me/notify", method: .put, headers: OwnerTests.bearer(token),
                                         body: JoinTests.json(NotifySettings(ntfy: address))).status
            }
            for inside in ["http://127.0.0.1:8080/admin", "http://localhost/x", "http://127.1/x", "http://2130706433/x", "http://[::1]/x",
                           "http://192.168.1.1/x", "http://10.0.0.5:5030/x", "http://169.254.169.254/latest", "http://100.100.100.100/x",
                           "http://[::ffff:127.0.0.1]/x", "http://[fd00::1]/x", "http://0.0.0.0/x"] {
                #expect(try await set(inside, friend) == .badRequest, "\(inside)")
            }
            #expect(await s.auth.ntfy("Ola") == nil)
            // The owner's own network is theirs to use: a self-hosted ntfy is often on it.
            #expect(try await set("http://192.168.1.20/mine", owner) == .noContent)
        }
        // One that was set before this was checked isn't posted to either.
        await s.auth.setNtfy("Ola", "http://127.0.0.1:8080/admin")
        let notifier = Notifier(auth: s.auth, config: s.config)
        await #expect(throws: Notifier.NotifyError.self) { try await notifier.test(user: "Ola") }
    }

    @Test func theOwnersNtfyIsForEveryoneOnTheServer() async throws {
        let s = try JoinTests.server(["MEMUSIC_NTFY_URL": "http://192.168.1.20:8090/owner"])
        defer { try? FileManager.default.removeItem(at: s.root) }
        let notifier = Notifier(auth: s.auth, config: s.config)
        #expect(await notifier.allows("http://192.168.1.20:8090/ola", for: "Ola"))
        #expect(!(await notifier.allows("http://192.168.1.20:5030/ola", for: "Ola")))
        #expect(!(await notifier.allows("http://192.168.1.21:8090/ola", for: "Ola")))
    }

    @Test func whatCountsAsOutside() {
        for inside: [UInt8] in [[0, 0, 0, 0], [10, 1, 2, 3], [127, 0, 0, 1], [100, 64, 0, 1], [169, 254, 169, 254], [172, 16, 0, 1], [172, 31, 255, 255],
                                [192, 168, 0, 1], [192, 0, 0, 1], [198, 18, 0, 1], [224, 0, 0, 1], [255, 255, 255, 255]] {
            #expect(!Outside.publicV4(inside), "\(inside)")
        }
        for outside: [UInt8] in [[1, 1, 1, 1], [100, 63, 0, 1], [100, 128, 0, 1], [172, 15, 0, 1], [172, 32, 0, 1], [192, 167, 0, 1], [198, 20, 0, 1], [223, 255, 255, 255]] {
            #expect(Outside.publicV4(outside), "\(outside)")
        }
        func v6(_ text: String) -> [UInt8] { JoinGate.ipv6(text) ?? [] }
        for inside in ["::", "::1", "::7f00:1", "::ffff:10.0.0.1", "64:ff9b::7f00:1", "fc00::1", "fd7a:115c:a1e0::1", "fe80::1", "febf::1", "ff02::1"] {
            #expect(!Outside.publicV6(v6(inside)), "\(inside)")
        }
        for outside in ["2606:4700:4700::1111", "::ffff:1.1.1.1", "64:ff9b::101:101", "fec0::1"] {
            #expect(Outside.publicV6(v6(outside)), "\(outside)")
        }
    }

    /// Five wrong codes in a minute keep the six-digit codes waiting. An invite's long code can't be guessed, so it isn't kept
    /// waiting with them, and wrong ones of that length keep nobody waiting.
    @Test func wrongCodesDontStopAnInvite() async throws {
        let s = try JoinTests.server(JoinTests.ask)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let invite = try await s.auth.newCode(urls: [], user: "Ola", priority: nil, days: 7)
        let short = try await s.auth.newCode(urls: [], user: "Kari", priority: nil, days: nil)
        for _ in 0 ..< 20 {
            await #expect(throws: HTTPError.self) { try await s.auth.pair(code: String(repeating: "x", count: 24), device: "x", from: nil) }
        }
        let wrong = short.code == "000000" ? "000001" : "000000"
        for _ in 0 ..< 5 {
            await #expect(throws: HTTPError.self) { try await s.auth.pair(code: wrong, device: "x", from: nil) }
        }
        do {
            _ = try await s.auth.pair(code: short.code, device: "Kari's iPhone", from: nil)
            Issue.record("a six-digit code still has to wait after five wrong ones")
        } catch let error as HTTPError {
            #expect(error.status == .tooManyRequests)
        }
        #expect(!(try await s.auth.pair(code: invite.code, device: "Ola's iPhone", from: nil)).isEmpty)
    }
}
