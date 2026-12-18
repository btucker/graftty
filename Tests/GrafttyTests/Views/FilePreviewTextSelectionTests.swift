import AppKit
import GhosttyKit
import GrafttyKit
import GrafttyProtocol
import Testing
import WebKit
@testable import Graftty

@MainActor
struct FilePreviewTextSelectionTests {
    @Test("@spec PREVIEW-1.27: When a Mac preview renders Markdown, the application shall use Ghostty's configured font size for proportional prose, use the configured terminal font families for fenced code, and highlight syntax for recognized language tags.")
    func usesGhosttyTypographyForMarkdown() async throws {
        _ = NSApplication.shared
        let markdown = """
        Paragraph

        ```swift
        // Visible comment
        let value = "<literal>"
        ```

        ```unrecognized
        let unchanged = 42
        ```
        """
        let file = try FilePreviewFile(.init(filename: "type.md", bytes: Data(markdown.utf8)))
        let html = try FilePreviewFile(.init(filename: "type.html",
            bytes: Data("<pre><code class='language-swift'>let html = true</code></pre>".utf8)))
        try #require(ghosttyInitWithoutArguments() == 0)
        let config = GhosttyConfig(loadUserConfig: false)
        let configURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "font-size = 19.5\nfont-family = Menlo\n".write(to: configURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: configURL) }
        configURL.path.withCString { ghostty_config_load_file(config.config, $0) }
        let theme = GhosttyTheme(config: config, portableConfig: "font-family = Menlo\n")
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let tray = NativeFilePreviewTray(preview: .init(files: [html, file, html]), onDismiss: {}, onInteraction: { _ in }, theme: theme)
        window.contentView = tray
        defer { tray.tearDown(); window.contentView = nil }
        let view = try #require(tray.subviews.compactMap { $0 as? WKWebView }.first)
        let htmlCode = "document.querySelector('code')?.textContent ?? ''"
        try await waitForText(htmlCode, in: view, expected: "let html = true")
        tray.nextFile()
        try await waitForText("document.querySelector('code .hljs-keyword')?.textContent ?? ''", in: view, expected: "let")
        try await waitForText("getComputedStyle(document.querySelector('p')).fontSize", in: view, expected: "19.5px")
        try await waitForText("String(getComputedStyle(document.querySelector('p')).fontFamily.includes('Menlo'))", in: view, expected: "false")
        try await waitForText("String(getComputedStyle(document.querySelector('pre code')).fontFamily.includes('Menlo'))", in: view, expected: "true")
        try await waitForText("document.querySelector('.language-swift')?.textContent.trim()", in: view,
                              expected: "// Visible comment\nlet value = \"<literal>\"")
        try await waitForText("String(document.querySelector('.language-unrecognized').children.length)", in: view, expected: "0")

        let gray = GhosttyTheme(backgroundRGB: .init(r: 0.5, g: 0.5, b: 0.5), foregroundRGB: .init(r: 0, g: 0, b: 0))
        tray.configure(theme: gray, navigation: nil)
        try await waitForText("document.querySelector('.hljs-keyword') && getComputedStyle(document.querySelector('.hljs-keyword')).color",
                              in: view, expected: "rgb(0, 0, 0)")
        try await waitForText("getComputedStyle(document.querySelector('.hljs-comment')).color", in: view, expected: "rgb(0, 0, 0)")
        tray.nextFile()
        try await waitForText(htmlCode, in: view, expected: "let html = true")
        try await waitForText("String(document.querySelector('code').children.length)", in: view, expected: "0")
    }

    @Test("@spec PREVIEW-1.26: When a Mac preview displays a Markdown file, the application shall render it as a selectable document using the active Ghostty theme.", arguments: [true, false])
    func rendersThemedMarkdown(windowed: Bool) async throws {
        _ = NSApplication.shared
        let markdown = """
        # Preview notes

        **Selectable** text and `inline code`.

        | Step | Status |
        | --- | --- |
        | Build | Ready |

        <script>document.body.replaceChildren()</script>
        """
        let file = try FilePreviewFile(.init(filename: "notes.MD", bytes: Data(markdown.utf8)))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let dark = GhosttyTheme(core: .init(backgroundRGB: .init(r: 0, g: 0, b: 0),
                                            foregroundRGB: .init(r: 1, g: 1, b: 1)))
        let light = GhosttyTheme(core: .init(backgroundRGB: .init(r: 1, g: 1, b: 1),
                                             foregroundRGB: .init(r: 0, g: 0, b: 0)))
        let tray = NativeFilePreviewTray(preview: .init(files: [file]), onDismiss: {}, onInteraction: { _ in },
                                         isWindowed: windowed, theme: dark)
        window.contentView = tray
        defer { tray.tearDown(); window.contentView = nil }
        let view = try #require(tray.subviews.compactMap { $0 as? WKWebView }.first)
        let heading = "document.querySelector('h1')?.textContent ?? ''"
        let background = "getComputedStyle(document.documentElement).backgroundColor"
        try await waitForText(heading, in: view, expected: "Preview notes")
        try await waitForText(background, in: view, expected: "rgb(0, 0, 0)")
        try await waitForText("getComputedStyle(document.querySelector('strong')).webkitUserSelect", in: view, expected: "text")
        try await waitForText("document.querySelector('td:last-child')?.textContent ?? ''", in: view, expected: "Ready")
        try await waitForText("String(document.querySelectorAll('script').length)", in: view, expected: "0")
        tray.configure(theme: light, navigation: nil)
        try await waitForText(background, in: view, expected: "rgb(255, 255, 255)")
        try await waitForText(heading, in: view, expected: "Preview notes")
        #expect(tray.quickLook.isHidden)
    }

    @Test("@spec PREVIEW-1.31: When a Mac preview displays HTML, the application shall run inline JavaScript in a sandbox that blocks external scripts, network requests and shared storage.")
    func sandboxedHTML() async throws {
        _ = NSApplication.shared
        let markup = """
        <button onclick="this.textContent = 'Clicked'">Waiting</button>
        <script>
          document.querySelector('button').textContent = 'Ready';
          try {
            localStorage.setItem('preview', 'value');
          } catch (error) {
            document.body.dataset.storageError = error.name;
          }
          document.addEventListener('securitypolicyviolation', event => {
            if (event.effectiveDirective === 'connect-src') document.body.dataset.blocked = 'yes';
          });
          fetch('https://example.invalid/').catch(() => {});
        </script>
        <script src="data:text/javascript,document.title='external'"></script>
        """
        let html = try FilePreviewFile(.init(filename: "interactive.html", bytes: Data(markup.utf8)))
        let tray = NativeFilePreviewTray(preview: .init(files: [html]), onDismiss: {}, onInteraction: { _ in })
        defer { tray.tearDown() }
        let view = try #require(tray.subviews.compactMap { $0 as? WKWebView }.first)
        try await waitForText("document.readyState === 'complete' && document.querySelector('button')?.textContent",
                              in: view, expected: "Ready")
        let result = try await view.evaluateJavaScript("""
            document.querySelector('button').click();
            [document.querySelector('button').textContent, document.body.dataset.storageError, document.title]
            """) as? [String]
        #expect(result == ["Clicked", "SecurityError", ""])
        try await waitForText("document.body.dataset.blocked", in: view, expected: "yes")
    }

    @Test("@spec PREVIEW-1.24: When a Mac preview displays HTML or plain text, the application shall allow the user to select and copy the displayed text in the window or inline tray.", arguments: [true, false])
    func selectDisplayedText(windowed: Bool) async throws {
        _ = NSApplication.shared
        let markup = """
        <style>p { user-select: none }</style>
        <p>A <b></b> passage.</p>
        <script>
          document.querySelector('b').textContent = 'short';
          window.addEventListener('copy', event => event.preventDefault(), true);
        </script>
        """
        let html = try FilePreviewFile(.init(filename: "report.html", bytes: Data(markup.utf8)))
        let plain = try FilePreviewFile(.init(filename: "notes.txt", bytes: Data("<literal> text".utf8)))
        let table = try FilePreviewFile(.init(filename: "table.csv", bytes: Data("a,b".utf8)))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let preview = ImagePreviewStore.Preview(files: [html, plain, table])
        let tray = NativeFilePreviewTray(preview: preview, onDismiss: {}, onInteraction: { _ in }, isWindowed: windowed)
        window.contentView = tray
        defer { tray.tearDown(); window.contentView = nil }
        for expected in ["A short passage.", "<literal> text"] {
            let view = try #require(tray.subviews.compactMap { $0 as? WKWebView }.first)
            try await waitForText("document.body?.innerText.trim() ?? ''", in: view, expected: expected)
            #expect(view.allowsMagnification)
            try await waitForText("getComputedStyle(document.body.firstElementChild).webkitUserSelect", in: view, expected: "text")
            #expect(window.makeFirstResponder(view))
            view.selectAll(nil)
            let selectedText = "window.getSelection().toString().trim()"
            try await waitForText(selectedText, in: view, expected: expected)
            // Exercise page interception without changing the system clipboard.
            let canCopy = try await view.evaluateJavaScript("""
                document.body.dispatchEvent(new Event('copy', { bubbles: true, cancelable: true }))
                """) as? Bool
            #expect(canCopy == true)
            tray.update(preview)
            let selection = try await view.evaluateJavaScript(selectedText) as? String
            #expect(selection == expected)
            tray.nextFile()
        }
        #expect(tray.quickLook.previewItem?.previewItemURL == table.url)
        #expect(!tray.quickLook.isHidden)
    }

    // WebKit loads the snapshot and applies AppKit editing commands in another process.
    private func waitForText(_ expression: String, in view: WKWebView, expected: String) async throws {
        let deadline = ContinuousClock.now + .seconds(45)
        var text: String?
        repeat {
            text = try await view.evaluateJavaScript(expression) as? String
            if text == expected { return }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        try #require(text == expected)
    }
}
