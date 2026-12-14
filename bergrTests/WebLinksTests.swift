import Foundation
import Testing
@testable import bergr

struct WebLinksTests {
    private func links(_ s: String) -> [URL] {
        var a = AttributedString(s)
        WebLinks.link(&a)
        return a.runs.compactMap(\.link)
    }

    @Test func bareAddressesLink() {
        #expect(links("see https://vault.example.com/wrapped/x.mp4 now") == [URL(string: "https://vault.example.com/wrapped/x.mp4")!])
        #expect(links("no address here, just a/path.swift").isEmpty)
        #expect(links("ftp://example.com").isEmpty)
    }

    @Test func existingLinksStay() {
        var a = AttributedString("https://a.example.com")
        a.link = URL(string: "https://b.example.com")
        WebLinks.link(&a)
        #expect(a.runs.compactMap(\.link) == [URL(string: "https://b.example.com")!])
    }

    @Test func wholeCodeSpan() {
        #expect(WebLinks.whole("https://vault.example.com/x.mp4")?.host == "vault.example.com")
        #expect(WebLinks.whole("curl https://x.example.com") == nil)
        #expect(WebLinks.whole("bergr/Chat/x.swift") == nil)
    }
}
