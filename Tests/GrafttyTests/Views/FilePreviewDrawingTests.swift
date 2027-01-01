import AppKit
import GrafttyCommandUI
import Testing
import WebKit
@testable import Graftty

/// AppKit never marks a window visible in a test process. WebKit and the preview both read this property.
final class UncoveredWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

@MainActor
@Suite("@spec PREVIEW-1.39: If a document loads in a visible Mac preview but WebKit does not draw it, then the application shall load it again in a new web view, and after two replacements also fail it shall report that the document could not be previewed.")
struct FilePreviewDrawingTests {
    @Test func replacesAViewThatDoesNotDraw() async throws {
        let (tray, window) = try makeTray(["board.html"])
        defer { tray.tearDown(); window.contentView = nil }
        let stalled = try #require(webView(in: tray))
        stalled.pageZoom = 1.5
        #expect(!stalled.frame.isEmpty)
        #expect(window.makeFirstResponder(stalled))
        var checked: [ObjectIdentifier] = []
        tray.drawsFrame = { view in
            checked.append(ObjectIdentifier(view))
            return view !== stalled
        }
        try await waitUntil { checked.count == 2 }
        let replacement = try #require(webView(in: tray))
        #expect(replacement !== stalled)
        #expect(stalled.superview == nil)
        #expect(replacement.pageZoom == 1.5)
        tray.layoutSubtreeIfNeeded()
        #expect(replacement.frame == stalled.frame)
        #expect(window.firstResponder === replacement)
        let text = try await replacement.evaluateJavaScript("document.body.innerText") as? String
        #expect(text == "board.html")
        #expect(errorLabel(in: tray).isHidden)
    }

    @Test func reportsADocumentThatNeverDraws() async throws {
        let (tray, window) = try makeTray(["first.html", "second.html"])
        defer { tray.tearDown(); window.contentView = nil }
        var checks = 0
        var draws = false
        tray.drawsFrame = { view in
            // A replacement can load before its first layout. The real check cannot tell yet either.
            guard !view.bounds.isEmpty else { return nil }
            checks += 1
            return draws
        }
        try await waitUntil { !errorLabel(in: tray).isHidden }
        #expect(checks == 3)
        #expect(errorLabel(in: tray).stringValue == "This document could not be previewed.")

        // Another file starts over.
        draws = true
        tray.nextFile()
        #expect(errorLabel(in: tray).isHidden)
        try await waitUntil { checks == 4 }
        #expect(errorLabel(in: tray).isHidden)
    }

    @Test func clearsTheReportWhenTheDocumentDrawsLater() async throws {
        let (tray, window) = try makeTray(["board.html"])
        defer { tray.tearDown(); window.contentView = nil }
        var draws = false
        tray.drawsFrame = { _ in draws }
        try await waitUntil { !errorLabel(in: tray).isHidden }
        let view = try #require(webView(in: tray))
        draws = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try await waitUntil { errorLabel(in: tray).isHidden }
        #expect(webView(in: tray) === view)
    }

    @Test func restoresAnOpenErrorWhenTheDocumentDrawsLater() async throws {
        let (tray, window) = try makeTray(["board.html"])
        defer { tray.tearDown(); window.contentView = nil }
        var draws = false
        tray.drawsFrame = { _ in draws }
        // Graftty refuses to open a downloaded HTML file.
        await tray.openInDefaultApp()
        let message = try #require(tray.openErrorMessage)
        try await waitUntil { errorLabel(in: tray).stringValue == "This document could not be previewed." }
        draws = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try await waitUntil { errorLabel(in: tray).stringValue == message }
        #expect(!errorLabel(in: tray).isHidden)
    }

    @Test(arguments: [true, false])
    func finishesACheckWhenTheFileChanges(draws: Bool) async throws {
        let (tray, window) = try makeTray(["board.html"])
        defer { tray.tearDown(); window.contentView = nil }
        let files = try ["v1", "v2"].map { try FilePreviewFile(.init(filename: "board.html", bytes: Data($0.utf8))) }
        let preview = ImagePreviewStore.Preview(files: [files[0]])
        tray.update(preview)
        let first = try #require(webView(in: tray))
        var checks = 0
        tray.drawsFrame = { view in
            checks += 1
            try? await Task.sleep(for: .milliseconds(200))
            return draws || view !== first
        }
        try await waitUntil { checks == 1 }
        tray.update(preview.revised(files: [files[1]], contentRevision: 1))
        try await waitUntil { checks == 2 }
        let shown = try #require(webView(in: tray))
        #expect((shown === first) == draws)
        let text = try await shown.evaluateJavaScript("document.body.innerText") as? String
        #expect(text == "v2")
    }

    @Test func releasesAClosedPreviewWhosePageNeverYields() async throws {
        let (tray, window) = try makeTray(["busy.html"], window: UncoveredWindow.self, contents: """
            <p>busy</p><script>addEventListener('load', () => setTimeout(() => { while (true); }, 200))</script>
            """)
        defer { tray.tearDown(); window.orderOut(nil); window.contentView = nil }
        window.orderFrontRegardless()
        weak var view: WKWebView?
        view = webView(in: tray)
        let live = tray.drawsFrame
        var asked = false
        tray.drawsFrame = { loaded in
            // Ask once the script holds the page, so WebKit never answers.
            try? await Task.sleep(for: .seconds(1))
            asked = true
            return await live(loaded)
        }
        try await waitUntil { asked }
        #expect(view != nil)
        tray.tearDown()
        try await waitUntil { view == nil }
    }

    @Test func checksAPreviewThatLoadsBeforeItHasRoom() async throws {
        let (tray, window) = try makeTray(["board.html"])
        defer { tray.tearDown() }
        window.contentView = nil
        tray.frame = .zero
        tray.layoutSubtreeIfNeeded()
        var hadRoom: [Bool] = []
        tray.drawsFrame = { hadRoom.append(!$0.bounds.isEmpty); return $0.bounds.isEmpty ? nil : true }
        try await waitUntil { hadRoom == [false] }
        tray.frame = .init(x: 0, y: 0, width: 500, height: 300)
        tray.layoutSubtreeIfNeeded()
        try await waitUntil { hadRoom == [false, true] }
    }

    @Test func checksACoveredPreviewWhenItsWindowAppears() async throws {
        let (tray, window) = try makeTray(["board.html"])
        defer { tray.tearDown(); window.contentView = nil }
        let view = try #require(webView(in: tray))
        var checks = 0
        var answer: Bool?
        tray.drawsFrame = { _ in checks += 1; return answer }
        try await waitUntil { checks == 1 }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try await waitUntil { checks == 2 }
        tray.isHidden = true
        tray.isHidden = false
        try await waitUntil { checks == 3 }
        answer = true
        window.contentView = nil
        window.contentView = tray
        try await waitUntil { checks == 4 }
        // A document that has drawn needs no further checks.
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try await Task.sleep(for: .milliseconds(100))
        #expect(checks == 4)
        #expect(webView(in: tray) === view)
    }

    @Test(arguments: ["page.html", "notes.md", "notes.txt"])
    func acceptsADocumentThatDraws(filename: String) async throws {
        let (tray, window) = try makeTray([filename], window: UncoveredWindow.self)
        defer { tray.tearDown(); window.contentView = nil }
        window.orderFrontRegardless()
        let view = try #require(webView(in: tray) as? SelectableFilePreview)
        let live = tray.drawsFrame
        var answers: [Bool?] = []
        tray.drawsFrame = { let answer = await live($0); answers.append(answer); return answer }
        try await waitUntil { !answers.isEmpty }
        #expect(answers == [true])
        #expect(webView(in: tray) === view)
    }

    private func makeTray(_ filenames: [String], window: NSWindow.Type = NSWindow.self,
                          contents: String? = nil) throws -> (NativeFilePreviewTray, NSWindow) {
        _ = NSApplication.shared
        let files = try filenames.map { try FilePreviewFile(.init(filename: $0, bytes: Data((contents ?? $0).utf8))) }
        let window = window.init(contentRect: .init(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let tray = NativeFilePreviewTray(preview: .init(files: files), onDismiss: {}, onInteraction: { _ in }, isWindowed: true)
        window.contentView = tray
        tray.layoutSubtreeIfNeeded()
        return (tray, window)
    }

    private func webView(in tray: NativeFilePreviewTray) -> WKWebView? {
        tray.subviews.compactMap { $0 as? WKWebView }.first
    }

    private func errorLabel(in tray: NativeFilePreviewTray) -> NSTextField {
        tray.subviews.compactMap { $0 as? NSTextField }.first!
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }
}
