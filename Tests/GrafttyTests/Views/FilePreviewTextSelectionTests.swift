import AppKit
import GrafttyKit
import Testing
import WebKit
@testable import Graftty

@MainActor
struct FilePreviewTextSelectionTests {
    @Test("@spec PREVIEW-1.24: When a Mac preview displays HTML or plain text, the application shall allow the user to select and copy the displayed text in the window or inline tray.", arguments: [true, false])
    func selectDisplayedText(windowed: Bool) async throws {
        _ = NSApplication.shared
        let markup = "<style>p { user-select: none }</style><p>A <b>short</b> passage.</p><script>document.body.replaceChildren()</script>"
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
