import Foundation
import Testing
@testable import GrafttyCommandUI

struct AgentLoopbackLinkTests {
    @Test func contextPreservesLiteralTextAndExternalDestinations() {
        let text = "[http://localhost:8888](https://example.org) [board](http://localhost:4321/view) \u{1F4CD}"
        var value = AttributedString(text)
        AgentLinkText.detect(in: &value)
        #expect(String(value.characters) == text)
        #expect(value.runs.compactMap { $0.link?.absoluteString } == ["http://localhost:4321/view"])
    }

    @Test("@spec PORTS-5.51: When chat renders Markdown or plain HTTP(S) loopback links, the application shall retain the complete URL for activation and avoid fetching local resources during rendering.")
    func loopbackChatLinks() {
        for address in ["http://localhost:49172/a%2Fb?q=1#tab", "https://127.0.0.1:49172/report.pdf"] {
            for source in [address, "[board](\(address))"] {
                let blocks = AgentChatMarkdown.blocks(source)
                #expect(blocks.first?.resource == nil)
                #expect(blocks.first?.text.runs.compactMap { $0.link?.absoluteString } == [address])
            }
        }
    }
}
