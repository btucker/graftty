import GrafttyProtocol
import UniformTypeIdentifiers
import WebKit

/// Displays the snapshot without granting the document access to its file system or the network.
@MainActor
public final class SelectableFilePreview: WKWebView, WKNavigationDelegate {
    private static let documentURL = URL(string: "graftty-preview://snapshot/document")!
    private static let markdownURL = URL(string: "graftty-preview://snapshot/markdown")!
    private var loadedDocumentURL: URL?
    private var installedSyntaxHighlighting = false

    private static let syntaxHighlighting: WKUserScript? = {
        guard let url = CommandUIResourceBundle.bundle?.url(forResource: "highlight.min", withExtension: "js"),
              let library = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let source = """
        (() => {
            if (location.href.split("#", 1)[0] !== "\(markdownURL.absoluteString)") return;
            const blocks = document.querySelectorAll('pre > code[class^="language-"]');
            if (!blocks.length) return;
            \(library)
            // Explicit language tags keep rendering predictable. Bound the work on large files.
            let remaining = 512 * 1024;
            for (const block of blocks) {
                const language = block.className.slice("language-".length).toLowerCase();
                if (!hljs.getLanguage(language)) continue;
                const code = block.textContent;
                if (code.length > 64 * 1024 || code.length > remaining) continue;
                remaining -= code.length;
                block.innerHTML = hljs.highlight(code, { language }).value;
            }
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
    }()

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

    public nonisolated static func textContentType(_ mime: String, bytes: Data) -> String {
        String(data: bytes, encoding: .utf8) == nil ? mime : mime + "; charset=utf-8"
    }

    public static func rendersHTML(_ url: URL) -> Bool { mimeType(for: url) == "text/html" }

    public static func rendersMarkdown(_ url: URL) -> Bool {
        url.isFileURL && ["md", "markdown", "mdown", "mkd", "mkdn"].contains(url.pathExtension.lowercased())
    }

    public static func rendersRichText(_ url: URL) -> Bool { rendersMarkdown(url) || rendersHTML(url) }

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

    public static func displaying(_ url: URL, markdownTheme: GhosttyThemeColors = .fallback,
                                  reusing existing: SelectableFilePreview? = nil) -> SelectableFilePreview? {
        let isMarkdown = rendersMarkdown(url)
        guard let mime = isMarkdown ? "text/html" : mimeType(for: url),
              let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let contents: Data
        let contentType: String
        if isMarkdown {
            guard let html = MarkdownPreview.document(from: bytes, theme: markdownTheme) else { return nil }
            contents = html
            contentType = "text/html; charset=utf-8"
        } else {
            contents = bytes
            contentType = textContentType(mime, bytes: bytes)
        }
        let document = isMarkdown ? markdownURL : documentURL
        let response = HTTPURLResponse(url: document, statusCode: 200, httpVersion: nil, headerFields: [
            "Content-Type": contentType,
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline' data:; img-src data:; font-src data:; media-src data:; base-uri 'none'; form-action 'none'",
            "X-DNS-Prefetch-Control": "off"
        ])!
        let view = existing ?? SelectableFilePreview()
        if isMarkdown, !view.installedSyntaxHighlighting, let syntaxHighlighting {
            view.configuration.userContentController.addUserScript(syntaxHighlighting)
            view.installedSyntaxHighlighting = true
        }
        view.loadedDocumentURL = document
        view.loadSimulatedRequest(URLRequest(url: document), response: response, responseData: contents)
        return view
    }

    private final class PinHandler: NSObject, WKScriptMessageHandler {
        var pins: [ChatPreviewPin] = []
        var focus: ((String) -> Void)?
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let id = message.body as? String,
                  pins.contains(where: { $0.agentID == id }) else { return }
            focus?(id)
        }
    }
    private var pinHandler: PinHandler?

    public func setAgentPins(_ pins: [ChatPreviewPin], focus: ((String) -> Void)?) {
        guard focus != nil || pinHandler != nil else { return }
        let handler: PinHandler
        if let existing = pinHandler { handler = existing }
        else {
            handler = PinHandler()
            configuration.userContentController.add(handler, contentWorld: .defaultClient, name: "focusChatAgent")
            pinHandler = handler
        }
        handler.focus = focus
        guard pins != handler.pins else { return }
        handler.pins = pins
        if !isLoading { installPins() }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { installPins() }

    private func installPins() {
        guard loadedDocumentURL == Self.documentURL, let handler = pinHandler else { return }
        let script = """
        for (const badge of (globalThis.grafttyPins || [])) badge.remove();
        globalThis.grafttyPins = [];
        const targets = Array.from(document.querySelectorAll('[data-agent-id], [data-path]')).slice(0, 2000);
        for (const pin of pins) {
            for (const node of targets) {
                const path = node.getAttribute('data-path');
                if (node.getAttribute('data-agent-id') !== pin.id && !(path && pin.paths.includes(path))) continue;
                const badge = document.createElement('button');
                badge.type = 'button';
                const dot = document.createElement('span');
                dot.textContent = '● ';
                dot.style.color = pin.status === 'Asking' ? '#e69119' : pin.status === 'Working' ? '#3989ef' : '#888';
                badge.append(dot, document.createTextNode(pin.name));
                badge.setAttribute('aria-label', pin.name + ', ' + pin.status);
                badge.addEventListener('click', e => {
                    if (e.isTrusted) webkit.messageHandlers.focusChatAgent.postMessage(pin.id);
                    e.preventDefault(); e.stopPropagation();
                });
                node.appendChild(badge);
                globalThis.grafttyPins.push(badge);
            }
        }
        """
        let values: [[String: Any]] = handler.pins.map { ["id": $0.agentID, "name": $0.name, "paths": $0.paths, "status": $0.status] }
        callAsyncJavaScript(script, arguments: ["pins": values], in: nil, in: .defaultClient, completionHandler: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Allow the initial document and its fragment links. A preview is not a browser.
        let url = navigationAction.request.url?.absoluteString.components(separatedBy: "#").first
        guard let loadedDocumentURL, navigationAction.targetFrame?.isMainFrame == true,
              url == loadedDocumentURL.absoluteString else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}
