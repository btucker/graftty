import UniformTypeIdentifiers
import WebKit

/// Displays the snapshot without granting the document access to its file system or the network.
@MainActor
public final class SelectableFilePreview: WKWebView, WKNavigationDelegate {
    private static let documentURL = URL(string: "graftty-preview://snapshot/document")!

    private static func mimeType(for url: URL) -> String? {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return nil }
        if type.conforms(to: .html) { return "text/html" }
        // Quick Look displays delimited text as a table.
        guard !type.conforms(to: .delimitedText) else { return nil }
        if type.conforms(to: .plainText) || [.json, .yaml, .xml].contains(type) || type.identifier == "public.css" {
            return "text/plain"
        }
        return nil
    }

    public static func rendersHTML(_ url: URL) -> Bool { mimeType(for: url) == "text/html" }

    private init() {
        let configuration = WKWebViewConfiguration()
        configuration.preferences.isTextInteractionEnabled = true
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        // Use an isolated world so the document can stay script-disabled.
        let selectionStyle = WKUserScript(source: """
            const sheet = new CSSStyleSheet();
            sheet.replaceSync("@layer { * { -webkit-user-select: text !important; user-select: text !important } }");
            document.adoptedStyleSheets.push(sheet);
            for (const element of document.querySelectorAll('[style*="user-select" i]')) {
                element.style.setProperty("user-select", "text", "important");
            }
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
        configuration.userContentController.addUserScript(selectionStyle)
        super.init(frame: .zero, configuration: configuration)
        navigationDelegate = self
        allowsLinkPreview = false
        #if os(macOS)
        allowsMagnification = true
        #endif
    }

    public static func displaying(_ url: URL, reusing existing: SelectableFilePreview? = nil) -> SelectableFilePreview? {
        guard let mime = mimeType(for: url), let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let document = documentURL
        let response = HTTPURLResponse(url: document, statusCode: 200, httpVersion: nil, headerFields: [
            "Content-Type": String(data: bytes, encoding: .utf8) == nil ? mime : mime + "; charset=utf-8",
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline' data:; img-src data:; font-src data:; media-src data:; base-uri 'none'; form-action 'none'",
            "X-DNS-Prefetch-Control": "off"
        ])!
        let view = existing ?? SelectableFilePreview()
        view.loadSimulatedRequest(URLRequest(url: document), response: response, responseData: bytes)
        return view
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Allow the initial document and its fragment links. A preview is not a browser.
        let url = navigationAction.request.url?.absoluteString.components(separatedBy: "#").first
        decisionHandler(navigationAction.targetFrame?.isMainFrame == true && url == Self.documentURL.absoluteString ? .allow : .cancel)
    }
}
