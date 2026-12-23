import Foundation
import Hummingbird
import HummingbirdTesting
import MeMusicCore
import Testing
@testable import MemusicServer

/// AGPL-3.0, section 13: everyone who uses the server over the network can find its code.
struct SourceLinkTests {
    @Test func everyoneIsToldWhereTheCodeIs() async throws {
        let mine = "https://example.com/my-server?tab=code&x=1"
        let s = try JoinTests.server(["MEMUSIC_SOURCE_URL": mine])
        defer { try? FileManager.default.removeItem(at: s.root) }
        try await JoinTests.app(s).test(.router) { client async throws in
            // Before pairing, and after.
            #expect(try await client.decode(ServerInfo.self, uri: "/v1/info", method: .get).source == mine)
            let paired = try await client.decode(ServerInfo.self, uri: "/v1/info", method: .get, headers: JoinTests.bearer(s.auth.adminToken))
            #expect(paired.source == mine)
            // On the page an invite opens, too.
            let page = String(buffer: try await client.execute(uri: "/invite", method: .get).body)
            #expect(page.contains("href=\"https://example.com/my-server?tab=code&amp;x=1\""))
        }
    }

    /// compose.yml passes it empty when it isn't set.
    @Test(arguments: [nil, "", "  ", "javascript:alert(1)", "my-server"]) func unsetOrNotAnAddress(_ value: String?) {
        #expect(ServerConfig.fromEnvironment(value.map { ["MEMUSIC_SOURCE_URL": $0] } ?? [:]).sourceURL == ServerConfig.originalSource)
    }
}
