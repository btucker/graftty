#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import QuickLook
import Testing
import UIKit
import WebKit
@testable import GrafttyMobileKit

@MainActor
@Suite("@spec IOS-12.7: When displaying an offered file, the application shall use the sandboxed document viewer for HTML and Markdown, Quick Look for other supported files, and the system sharing interface for other file types.")
struct NativeFilePreviewTests {
    @Test(arguments: ["html", "md", "markdown"])
    func standaloneRichTextUsesWebView(extension suffix: String) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + suffix)
        try Data("Preview".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = NativeFilePreview.makeController(url: url, dataSource: NativeFilePreview.Coordinator(url: url))
        #expect(controller.view is WKWebView)
    }

    @Test("@spec PREVIEW-2.22: While a mobile Markdown or HTML preview is displayed, the application shall support Command-plus and Command-minus from a hardware keyboard.")
    func keyboardZoom() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        try Data("# Test".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = NativeFilePreview.makeController(url: url, dataSource: NativeFilePreview.Coordinator(url: url))
        let web = try #require(controller.view as? WKWebView)
        let shortcuts: [(String, UIKeyModifierFlags)] = [
            ("+", .command), ("-", .command), ("=", [.command, .shift]), ("-", .command)
        ]
        for (input, flags) in shortcuts {
            let command = try #require(controller.keyCommands?.first { $0.input == input && $0.modifierFlags == flags })
            let action = try #require(command.action)
            // This test bundle runs without a host application.
            try #require(controller.canPerformAction(action, withSender: command))
            _ = controller.perform(action, with: command)
            #expect(input == "-" ? web.pageZoom == 1 : web.pageZoom > 1)
        }
    }

    @Test("@spec PREVIEW-2.18: When a mobile preview displays HTML, the application shall run inline JavaScript in a sandbox with an opaque origin.")
    func sandboxedHTML() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".html")
        let html = """
        <button>Waiting</button>
        <script>
          const button = document.querySelector('button');
          button.onclick = () => button.textContent = 'Clicked';
        </script>
        """
        try Data(html.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await checkPreview(url: url, expression: """
            document.querySelector('button')?.click();
            [document.querySelector('button')?.textContent, self.origin]
            """, expected: ["Clicked", "null"])
    }

    @Test("@spec PREVIEW-2.15: When a mobile preview collection includes a Markdown file, the application shall render it as a selectable document using the host's Ghostty colors and font size, use the configured terminal font families for fenced code, and highlight syntax for recognized language tags.")
    func rendersThemedMarkdown() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".markdown")
        let markdown = """
        # Mobile notes

        **Selectable** text.

        ```python
        def hello():
            return 42
        ```
        """
        try Data(markdown.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let theme = GhosttyThemeColors(parsingConfigText: """
            background = #fbf1c7
            foreground = #3c3836
            font-size = 15.5
            font-family = Menlo
            palette = 5=#772266
            """)
        #expect(MobilePreviewCollection.canPreview(url))
        let expression = """
        [document.querySelector('h1')?.textContent,
         getComputedStyle(document.documentElement).backgroundColor,
         document.body && getComputedStyle(document.body).color,
         document.querySelector('strong') && getComputedStyle(document.querySelector('strong')).webkitUserSelect,
         getComputedStyle(document.documentElement).fontSize,
         document.querySelector('code') && String(getComputedStyle(document.querySelector('code')).fontFamily.includes('Menlo')),
         document.querySelector('code .hljs-keyword')?.textContent,
         document.querySelector('code .hljs-keyword') && getComputedStyle(document.querySelector('code .hljs-keyword')).color]
        """
        let expected = ["Mobile notes", "rgb(251, 241, 199)", "rgb(60, 56, 54)", "text",
                        "15.5px", "true", "def", "rgb(119, 34, 102)"]
        try await checkPreview(url: url, theme: theme, expression: expression, expected: expected)
    }

    private func checkPreview(url: URL, theme: GhosttyThemeColors? = nil,
                              expression: String, expected: [String]) async throws {
        // A cold simulator can leave the first WebContent process unresponsive.
        // Recreate only a stalled view. Evaluate the loaded document exactly once.
        // Leave room for setup and evaluation within the runner's 120-second limit.
        for timeout in [30, 75] {
            let controller = NativeFilePreview.makeController(url: url, dataSource: NativeFilePreview.Coordinator(url: url),
                                                              collectionTheme: theme)
            let web = try #require(controller.view as? WKWebView)
            let deadline = ContinuousClock.now + .seconds(timeout)
            while (web.isLoading || web.url == nil) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            if web.isLoading || web.url == nil {
                web.stopLoading()
                continue
            }
            let result = try await web.evaluateJavaScript(expression) as? [String]
            #expect(result == expected)
            return
        }
        Issue.record("WebKit did not load the preview document")
    }

    @Test("@spec PREVIEW-2.4: When a mobile preview collection uses Quick Look for every file, the application shall provide all files to one native Quick Look controller in request order with a Done action.")
    func collectionUsesNativeNavigation() throws {
        let urls = ["one.png", "two.csv", "three.pdf"].map { URL(fileURLWithPath: "/tmp/" + $0) }
        var dismissed = false
        let coordinator = NativeImagePreview.Coordinator(urls: urls, dismiss: { dismissed = true })
        let navigation = NativeImagePreview.makeController(coordinator: coordinator)
        let controller = try #require(navigation.topViewController as? QLPreviewController)
        #expect(coordinator.source.numberOfPreviewItems(in: controller) == 3)
        for index in urls.indices {
            #expect(coordinator.source.previewController(controller, previewItemAt: index).previewItemURL == urls[index])
        }
        coordinator.done()
        #expect(dismissed)
    }

    @Test("A revised collection reaches the Quick Look controller that is already open.")
    func revisedFilesReachMountedController() throws {
        let coordinator = NativeImagePreview.Coordinator(urls: [URL(fileURLWithPath: "/tmp/old/plan.html")], dismiss: {})
        let navigation = NativeImagePreview.makeController(coordinator: coordinator)
        let controller = try #require(navigation.topViewController as? QLPreviewController)
        let revised = URL(fileURLWithPath: "/tmp/new/plan.html")
        NativeImagePreview.apply([revised], to: coordinator, in: navigation)
        #expect(navigation.topViewController === controller)
        #expect(coordinator.source.previewController(controller, previewItemAt: 0).previewItemURL == revised)
    }

    @Test("@spec IMAGE-2.8: When a mobile image opens, the application shall use a native Quick Look controller in a navigation container with a Done action and the system image zoom and sharing interface.")
    func imageUsesQuickLookWithNativeNavigationAndDone() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(QLPreviewController.canPreview(url as NSURL))
        var dismissed = false
        let source = NativeImagePreview.Coordinator(url: url, dismiss: { dismissed = true })
        let navigation = NativeImagePreview.makeController(coordinator: source)
        let preview = try #require(navigation.topViewController as? QLPreviewController)
        #expect(preview.dataSource === source.source)
        #expect(source.source.previewController(preview, previewItemAt: 0).previewItemURL == url)
        let items = (preview.navigationItem.leftBarButtonItems ?? []) + (preview.navigationItem.rightBarButtonItems ?? [])
        let done = try #require(items.first { $0.accessibilityLabel == "Done" })
        #expect(done.target === source)
        source.done()
        #expect(dismissed)
    }
    @Test(arguments: ["csv", "txt"])
    func supportedPlainFilesUseQuickLook(extension suffix: String) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + suffix)
        try Data("hello".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = NativeFilePreview.Coordinator(url: url)
        #expect(QLPreviewController.canPreview(url as NSURL))
        let controller = NativeFilePreview.makeController(url: url, dataSource: source)
        #expect(controller is QLPreviewController)
        #expect(source.numberOfPreviewItems(in: QLPreviewController()) == 1)
        #expect(source.previewController(QLPreviewController(), previewItemAt: 0).previewItemURL == url)
    }

    @Test func unsupportedFilesUseSystemSharingFallback() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".graftty-unknown-preview")
        try Data([0, 1, 2, 3]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = NativeFilePreview.Coordinator(url: url)
        #expect(!QLPreviewController.canPreview(url as NSURL))
        #expect(NativeFilePreview.makeController(url: url, dataSource: source) is UIActivityViewController)
    }
}
#endif
