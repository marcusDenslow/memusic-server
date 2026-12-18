import Foundation
import MeMusicCore
import Testing

/// Invite links: the website's join page carries the server and the code after the `#`, and only addresses a person
/// outside can use.
@Suite struct InviteTests {
    @Test func joinLinkKeepsEverythingAfterTheHash() throws {
        let code = PairCode(code: "abc123def456ghi789jkl012", expires: 0,
                            urls: ["http://100.64.0.1:8484", "https://music.example.org/memusic", "http://192.168.1.2:8484"])
        #expect(code.publicURLs == ["https://music.example.org/memusic"])
        let link = PairCode.join(site: "https://memusic.example/", urls: code.publicURLs, code: code.code)
        #expect(link.hasPrefix("https://memusic.example/join#url="))
        let fragment = try #require(URL(string: link)?.fragment(percentEncoded: true))
        var c = URLComponents()
        c.percentEncodedQuery = fragment
        #expect(c.queryItems?.first { $0.name == "url" }?.value == "https://music.example.org/memusic")
        #expect(c.queryItems?.first { $0.name == "code" }?.value == code.code)
    }

    @Test func withoutHttpsEveryAddressGoes() {
        let code = PairCode(code: "x", expires: 0, urls: ["http://100.64.0.1:8484", "http://192.168.1.2:8484"])
        #expect(code.publicURLs == code.urls)
    }
}
