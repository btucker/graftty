import CoreGraphics
import Testing
@testable import GrafttyCommandUI

@MainActor struct PanelSVGTests {
    private nonisolated static func svg(_ inside: String, _ attributes: String = "viewBox='0 0 800 450'") -> String { "<svg \(attributes)>\(inside)</svg>" }

    @Test("""
    @spec CHAT-8.8: If an agent's drawing holds a script, an event handler, other documents or an address outside itself, or cannot be read, \
    then the application shall not draw it and shall say so.
    """, arguments: [
        svg("<script>alert(1)</script>"), svg("<rect onclick='a()'/>"), svg("<foreignObject><p/></foreignObject>"),
        svg("<image href='https://example.com/a.png'/>"), svg("<image href='data:image/svg+xml,x'/>"),
        svg("<use xlink:href='other.svg#a'/>"), svg("<rect fill='url(https://example.com/a)'/>"),
        svg("<style>@import 'https://example.com/a.css';</style>"), svg("<style>rect{fill:u\\72l(https://example.com)}</style>"),
        svg("<g inkscape:label='a'/>"), "<svg xmlns='http://www.w3.org/2000/svg/'/>",
        svg("<rect"), "", "<p/>", "<!DOCTYPE svg [<!ENTITY a 'b'>]>" + svg("&a;"), svg(String(repeating: "<g/>", count: 100_000)),
    ])
    func unsafeDrawingsAreRefused(source: String) {
        #expect(PanelSVG(source) == nil)
    }

    @Test func drawingsKeepTheirShape() throws {
        let plain = try #require(PanelSVG(Self.svg("<defs><marker id='a'/></defs><path d='M0 0h9' marker-end='url(#a)'/><text>Mac</text>")))
        #expect(plain.size == CGSize(width: 800, height: 450))
        #expect(plain.source.contains("xmlns=\"http://www.w3.org/2000/svg\""), "WebKit draws no image without it")
        #expect(try #require(PanelSVG(Self.svg("", "width='20px' height='10'"))).size == CGSize(width: 20, height: 10))
        #expect(PanelSVG(Self.svg("<image href='data:image/png;base64,AAAA'/>")) != nil)
    }

    @Test func aDrawingGetsTheNamespacesThatItLeavesOut() throws {
        let linked = try #require(PanelSVG("<!-- <svg> -->\n" + Self.svg("<path id='a' d='M0 0h9'/><use xlink:href='#a'/>")))
        #expect(linked.source.hasPrefix("<!-- <svg> -->\n<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" viewBox"))
        let whole = Self.svg("<use xlink:href='#a'/>", "xmlns='http://www.w3.org/2000/svg' xmlns:xlink='http://www.w3.org/1999/xlink'")
        #expect(try #require(PanelSVG(whole)).source == whole)
    }

    @Test func thePageOfADrawingAllowsNothingElse() throws {
        let page = PanelDrawing.page(for: try #require(PanelSVG(Self.svg("<text>\"&lt;/body></text>"))))
        #expect(page.contains("default-src 'none'"))
        #expect(page.contains("<img alt=\"\" src=\"data:image/svg+xml;base64,"))
        #expect(!page.contains("&lt;/body>"))
    }
}
