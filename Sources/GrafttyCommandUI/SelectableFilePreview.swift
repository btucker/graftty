import GrafttyProtocol
import UniformTypeIdentifiers
import WebKit

/// Displays the snapshot without granting the document access to its file system or the network.
@MainActor
public final class SelectableFilePreview: WKWebView, WKNavigationDelegate {
    private static let htmlURL = URL(string: "graftty-preview://snapshot/document")!
    private static let textURL = URL(string: "graftty-preview://snapshot/text")!
    private static let markdownURL = URL(string: "graftty-preview://snapshot/markdown")!
    nonisolated static let staticContentPolicy = "default-src 'none'; style-src 'unsafe-inline' data:; img-src data:; font-src data:; media-src data:; base-uri 'none'; form-action 'none'"
    // Both the native viewer and mobile browser handoff render one self-contained snapshot.
    public nonisolated static let htmlContentSecurityPolicy = "sandbox allow-scripts; script-src 'unsafe-inline'; " + staticContentPolicy
    package var openLink: @MainActor (URL) async throws -> Void = PreviewBrowserHandoff.openBrowser
    package var onLinkOpened: ((_ success: Bool) -> Void)?
    package var onLoaded: (() -> Void)?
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
        // Preserve native Copy before page handlers can cancel it or replace the selection.
        let nativeCopy = WKUserScript(source: """
            window.addEventListener('copy', event => event.stopImmediatePropagation(), true);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
        configuration.userContentController.addUserScript(nativeCopy)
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
        let document: URL
        if isMarkdown {
            guard let html = MarkdownPreview.document(from: bytes, theme: markdownTheme) else { return nil }
            document = markdownURL
            contents = html
            contentType = "text/html; charset=utf-8"
        } else {
            document = mime == "text/html" ? htmlURL : textURL
            contents = bytes
            contentType = textContentType(mime, bytes: bytes)
        }
        let response = HTTPURLResponse(url: document, statusCode: 200, httpVersion: nil, headerFields: [
            "Content-Type": contentType,
            "Content-Security-Policy": document == htmlURL ? htmlContentSecurityPolicy : staticContentPolicy,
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

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    package func adjustZoom(increase: Bool) {
        // Use integer steps so a plus/minus pair returns to exactly 100%.
        let step = (pageZoom * 10).rounded() + (increase ? 1 : -1)
        pageZoom = min(30, max(5, step)) / 10
    }

    #if os(macOS)
    private var isOnScreen: Bool {
        window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor && !bounds.isEmpty
    }

    /// Reports whether WebKit is drawing the document, or nil when the view is covered and draws no frames.
    ///
    /// macOS sometimes fails to register a new web process with RunningBoard. WebKit then treats
    /// the process as suspended and hides its page, although the document loaded and still runs scripts.
    package func drawsFrame() async -> Bool? {
        guard isOnScreen else { return nil }
        // The async overload ignores cancellation, so a page that never yields would keep its closed view alive.
        let (answers, continuation) = AsyncStream.makeStream(of: Bool?.self)
        // Count time on the page's own timers, so a script that keeps the page busy delays both answers.
        // Ask for two frames, because a hidden page still gets a single one every few seconds.
        callAsyncJavaScript("""
            let frames = 0;
            const count = () => { if (++frames < 2) requestAnimationFrame(count) };
            requestAnimationFrame(count);
            for (let i = 0; i < 20 && frames < 2; i++) await new Promise(resolve => setTimeout(resolve, 100));
            return frames === 2;
            """, arguments: [:], in: nil, in: .defaultClient) { result in
            continuation.yield((try? result.get()) as? Bool)
            continuation.finish()
        }
        let drew = await answers.first { _ in true } ?? nil
        // A sleeping display draws no frames either, although its windows can still count as visible.
        return drew == false && (!isOnScreen || CGDisplayIsAsleep(CGMainDisplayID()) != 0) ? nil : drew
    }
    #endif

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onLoaded?() }

    func shouldOpenExternally(_ url: URL, type: WKNavigationType) -> Bool {
        loadedDocumentURL == Self.markdownURL && type == .linkActivated
            && ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && url.host?.isEmpty == false
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        preferences: WKWebpagePreferences,
                        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        // Allow the initial document and its fragment links. A preview is not a browser.
        let url = navigationAction.request.url?.absoluteString.components(separatedBy: "#").first
        guard let loadedDocumentURL, navigationAction.targetFrame?.isMainFrame == true,
              url == loadedDocumentURL.absoluteString else {
            decisionHandler(.cancel, preferences)
            if navigationAction.sourceFrame.isMainFrame,
               navigationAction.sourceFrame.request.url?.absoluteString.components(separatedBy: "#").first == Self.markdownURL.absoluteString,
               let target = navigationAction.request.url,
               shouldOpenExternally(target, type: navigationAction.navigationType) {
                Task { [weak self, openLink, onLinkOpened] in
                    let success = (try? await openLink(target)) != nil
                    if self?.window != nil { onLinkOpened?(success) }
                }
            }
            return
        }
        preferences.allowsContentJavaScript = loadedDocumentURL == Self.htmlURL
        decisionHandler(.allow, preferences)
    }
}
