import AppKit
@testable import GrafttyCommandUI
import Testing
import WebKit
@testable import Graftty

@MainActor
struct PreviewInteractionTests {
    @Test("@spec PREVIEW-1.33: When the user activates a web link in a Markdown preview on Mac or mobile, the application shall open it externally and keep the preview in place.")
    func externalLinks() async throws {
        _ = NSApplication.shared
        let link = "[Docs](https://example.org/docs#here)"
        let file = try FilePreviewFile(.init(filename: "notes.md", bytes: Data(link.utf8)))
        let html = try FilePreviewFile(.init(filename: "notes.html", bytes: Data()))
        let tray = NativeFilePreviewTray(preview: .init(files: [file, html]), onDismiss: {}, onInteraction: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tray
        defer { tray.tearDown(); window.contentView = nil }
        let view = try #require(tray.subviews.compactMap { $0 as? SelectableFilePreview }.first)
        let url = try #require(URL(string: "https://example.org/docs#here"))
        #expect(view.shouldOpenExternally(url, type: .linkActivated))
        #expect(!view.shouldOpenExternally(url, type: .other))
        for link in ["file:///private/a", "javascript:alert(1)", "custom://open", "graftty-preview://snapshot/markdown#here"] {
            let blocked = try #require(URL(string: link))
            #expect(!view.shouldOpenExternally(blocked, type: .linkActivated))
        }
        var opened: [URL] = []
        view.openLink = { _ in throw URLError(.cannotLoadFromNetwork) }
        let deadline = ContinuousClock.now + .seconds(15)
        while view.isLoading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let document = view.url
        _ = try await view.evaluateJavaScript("document.querySelector('a').click()")
        while tray.openErrorMessage == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(tray.openErrorMessage != nil)
        view.openLink = { opened.append($0) }
        _ = try await view.evaluateJavaScript("document.querySelector('a').click()")
        while opened.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(tray.openErrorMessage == nil)
        #expect(opened == [url])
        #expect(view.url == document)
        tray.nextFile()
        #expect(!view.shouldOpenExternally(url, type: .linkActivated))
    }

    @Test("@spec PREVIEW-1.34: While a Mac preview window or focused inline tray displays text, the application shall zoom the document with Command-plus and Command-minus without resizing terminal text.", arguments: [true, false])
    func zoom(windowed: Bool) throws {
        _ = NSApplication.shared
        let file = try FilePreviewFile(.init(filename: "notes.md", bytes: Data()))
        let tray = NativeFilePreviewTray(preview: .init(files: [file]), onDismiss: {}, onInteraction: { _ in }, isWindowed: windowed)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tray
        defer { tray.tearDown(); window.contentView = nil }
        let view = try #require(tray.subviews.compactMap { $0 as? WKWebView }.first)
        func key(_ character: String, _ flags: NSEvent.ModifierFlags = .command) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: character == "-" ? 27 : 24))
            return window.performKeyEquivalent(with: event)
        }
        if !windowed {
            window.makeFirstResponder(nil)
            _ = try key("=")
            #expect(view.pageZoom == 1)
            tray.claimFocus()
        }
        #expect(try key("+", [.command, .shift]))
        #expect(view.pageZoom > 1)
        #expect(try key("-"))
        #expect(view.pageZoom == 1)
        #expect(try key("="))
        #expect(view.pageZoom > 1)
        _ = try key("-", [.command, .option])
        #expect(view.pageZoom > 1)
    }

    @Test("@spec PREVIEW-1.35: When a Markdown file is selected, the application shall offer to open its themed HTML rendering in the default browser without exposing the source file.")
    func openRenderedMarkdown() async throws {
        _ = NSApplication.shared
        let file = try FilePreviewFile(.init(filename: "notes.MD", bytes: Data("# Résumé\n\n<script>bad()</script>".utf8)))
        let plain = try FilePreviewFile(.init(filename: "report.txt", bytes: Data()))
        let tray = NativeFilePreviewTray(preview: .init(files: [file, plain]), onDismiss: {}, onInteraction: { _ in })
        defer { tray.tearDown() }
        #expect(!tray.browser.isHidden && !tray.open.isHidden)
        try await PreviewBrowserHandoff.open(file.url, theme: .fallback) { url in
            let (data, response) = try await URLSession.shared.data(from: url)
            let html = String(decoding: data, as: UTF8.self)
            #expect(html.contains("<h1>Résumé</h1>"))
            #expect(!html.contains("bad()"))
            #expect(response.mimeType == "text/html")
            let policy = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Security-Policy")
            #expect(policy?.contains("default-src 'none'") == true)
            #expect(policy?.contains("allow-scripts") == false)
        }
        tray.nextFile()
        #expect(tray.browser.isHidden)
    }
}
