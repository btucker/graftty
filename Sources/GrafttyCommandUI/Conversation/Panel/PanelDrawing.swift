import GrafttyProtocol
import SwiftUI
import WebKit

/// An agent's SVG that holds only its own shapes and words.
struct PanelSVG: Equatable, Sendable {
    let source: String
    let size: CGSize

    private static let namespace = "http://www.w3.org/2000/svg"
    private static let linkNamespace = "http://www.w3.org/1999/xlink"
    /// A document type without rules of its own. Many programs write one, and nothing here needs it.
    private static let plainDocumentType = #"<!DOCTYPE[^\[<>]*>"#
    /// Takes each part whole, because a long file must not be read again and again.
    private static let rootStart = #"^\x{FEFF}?(?>\s+|(?s:<\?.*?\?>)|(?s:<!--.*?-->)|"# + plainDocumentType + #")*+<(?:[\w.-]+:)?svg(?=[\s/>])"#
    static let mostBytes = 256 * 1024

    static func isDrawing(_ text: String) -> Bool { text.range(of: rootStart, options: [.regularExpression, .caseInsensitive]) != nil }

    init?(_ source: String) {
        let source = source.replacingOccurrences(of: Self.plainDocumentType, with: "", options: [.regularExpression, .caseInsensitive])
        guard source.utf8.count <= Self.mostBytes, source.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              source.range(of: "<!ENTITY", options: .caseInsensitive) == nil, source.range(of: "<?xml-stylesheet", options: .caseInsensitive) == nil else { return nil }
        let reader = Reader(), parser = XMLParser(data: Data(source.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.isSafe, let size = reader.size else { return nil }
        self.size = size
        // WebKit draws nothing at all when a namespace is missing.
        let missing = (reader.hasNamespace ? "" : " xmlns=\"\(Self.namespace)\"") + (reader.lacksLinkNamespace ? " xmlns:xlink=\"\(Self.linkNamespace)\"" : "")
        guard let root = source.range(of: Self.rootStart, options: .regularExpression) else { return nil }
        self.source = source.replacingCharacters(in: root.upperBound ..< root.upperBound, with: missing)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        private(set) var isSafe = true
        private(set) var size: CGSize?
        private(set) var hasNamespace = false
        private(set) var lacksLinkNamespace = false
        private var prefixes: Set<String> = ["xml", "xmlns"]
        private var style: String?

        private static let refused: Set<String> = ["script", "foreignobject", "iframe", "object", "embed", "audio", "video", "handler", "listener"]
        private static let fallback = CGSize(width: 800, height: 450)

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            let name = Self.local(element)
            if size == nil {
                guard name == "svg" else { return refuse(parser) }
                hasNamespace = attributes["xmlns"] != nil || element.contains(":")
                guard attributes["xmlns"] ?? PanelSVG.namespace == PanelSVG.namespace else { return refuse(parser) }
                size = Self.size(attributes)
            }
            prefixes.formUnion(attributes.keys.filter { $0.hasPrefix("xmlns:") }.map(Self.local))
            for prefix in ([element] + attributes.keys).compactMap(Self.prefix) where !prefixes.contains(prefix) {
                guard prefix == "xlink" else { return refuse(parser) }
                lacksLinkNamespace = true
            }
            guard !Self.refused.contains(name) else { return refuse(parser) }
            if name == "style" { style = "" }
            for (attribute, value) in attributes {
                let attribute = Self.local(attribute)
                if attribute.hasPrefix("on") || attribute == "href" && !Self.isOwn(value) || attribute != "href" && !Self.isOwnStyle(value) {
                    return refuse(parser)
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) { style? += text }
        func parser(_ parser: XMLParser, foundCDATA data: Data) { style? += String(decoding: data, as: UTF8.self) }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            guard Self.local(element) == "style", let text = style else { return }
            style = nil
            if !Self.isOwnStyle(text) { refuse(parser) }
        }

        private func refuse(_ parser: XMLParser) {
            isSafe = false
            parser.abortParsing()
        }

        private static func local(_ name: String) -> String { String(name[(name.lastIndex(of: ":").map(name.index(after:)) ?? name.startIndex)...]).lowercased() }

        private static func prefix(_ name: String) -> String? { name.firstIndex(of: ":").map { name[..<$0].lowercased() } }

        private static func isOwn(_ address: String) -> Bool {
            let address = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return address.hasPrefix("#") || ["png", "jpeg", "gif", "webp"].contains { address.hasPrefix("data:image/\($0);base64,") }
        }

        private static func isOwnStyle(_ style: String) -> Bool {
            let style = style.lowercased()
            // CSS can spell any word with a backslash.
            guard !style.contains("\\"), !style.contains("@import"), !style.contains("image-set") else { return false }
            return style.components(separatedBy: "url(").dropFirst().allSatisfy { rest in
                isOwn(rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\"'"))))
            }
        }

        private static func size(_ attributes: [String: String]) -> CGSize {
            let box = (attributes["viewBox"] ?? "").split { $0 == " " || $0 == "," }.compactMap { Double($0) }
            if box.count == 4 { return shown(box[2], box[3]) }
            func length(_ name: String) -> Double {
                (attributes[name] ?? "").prefixMatch(of: #/\s*(\d+(?:\.\d+)?)(?:px)?\s*$/#).flatMap { Double($0.1) } ?? 0
            }
            return shown(length("width"), length("height"))
        }

        private static func shown(_ width: Double, _ height: Double) -> CGSize {
            guard width.isFinite, height.isFinite, width > 0, height > 0, (0.1...10).contains(width / height) else { return fallback }
            return CGSize(width: width, height: height)
        }
    }
}

/// Draws an SVG as a picture in a page without scripts and without a network. A new one fades in.
@MainActor final class PanelDrawing: WKWebView, WKNavigationDelegate {
    private var svg: PanelSVG?

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        super.init(frame: .zero, configuration: configuration)
        navigationDelegate = self
        #if os(iOS)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        #endif
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if os(macOS)
    /// A web view keeps the wheel for itself, and the panel has to scroll.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #endif

    static func page(for svg: PanelSVG) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(SelectableFilePreview.staticContentPolicy)">
        <style>html,body{margin:0;background:#fff;overflow:hidden}img{display:block;width:100%;height:100vh;object-fit:contain;animation:come \(ConversationMotion.fadeIn)s}@keyframes come{from{opacity:0}}</style>
        </head><body><img alt="" src="data:image/svg+xml;base64,\(Data(svg.source.utf8).base64EncodedString())"></body></html>
        """
    }

    func show(_ svg: PanelSVG) {
        guard svg != self.svg else { return }
        self.svg = svg
        loadHTMLString(Self.page(for: svg), baseURL: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.navigationType == .other && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }

    /// Without this, a drawing whose process ended would stay white.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let svg else { return }
        self.svg = nil
        show(svg)
    }
}

#if os(macOS)
private typealias ViewRepresentable = NSViewRepresentable
#else
private typealias ViewRepresentable = UIViewRepresentable
#endif

struct PanelDrawingView: View {
    let svg: PanelSVG

    var body: some View {
        Page(svg: svg)
            .aspectRatio(svg.size, contentMode: .fit)
            .padding(PanelMetrics.picturePadding)
            .background(.white, in: RoundedRectangle(cornerRadius: PanelMetrics.pictureRadius))
    }

    private struct Page: ViewRepresentable {
        let svg: PanelSVG
        #if os(macOS)
        func makeNSView(context: Context) -> PanelDrawing { PanelDrawing() }
        func updateNSView(_ view: PanelDrawing, context: Context) { view.show(svg) }
        #else
        func makeUIView(context: Context) -> PanelDrawing { PanelDrawing() }
        func updateUIView(_ view: PanelDrawing, context: Context) { view.show(svg) }
        #endif
    }
}

/// A page that an agent made, in the viewer that previews use.
struct PanelPageView: View {
    let url: URL
    let theme: GhosttyThemeColors

    var body: some View { Page(url: url, theme: theme).id(url) }

    private struct Page: ViewRepresentable {
        let url: URL
        let theme: GhosttyThemeColors
        #if os(macOS)
        func makeNSView(context: Context) -> NSView { SelectableFilePreview.displaying(url, markdownTheme: theme) ?? NSView() }
        func updateNSView(_ view: NSView, context: Context) {}
        #else
        func makeUIView(context: Context) -> UIView { SelectableFilePreview.displaying(url, markdownTheme: theme) ?? UIView() }
        func updateUIView(_ view: UIView, context: Context) {}
        #endif
    }
}
