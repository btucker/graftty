import AppKit
import GrafttyKit
import QuickLookUI
import Testing
@testable import Graftty

@MainActor
struct FilePreviewCollectionTests {
    @Test("@spec PREVIEW-1.29: When the Mac stores a downloaded preview, it shall quarantine the file and block external launch of active content.")
    func quarantinesDownloadedHTMLAndBlocksOpen() async throws {
        for name in ["page.html", "script.command", "configuration.terminal", "link.webloc"] {
            let file = try FilePreviewFile(.init(filename: name, bytes: Data()))
            #expect(getxattr(file.url.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
            let tray = NativeFilePreviewTray(preview: .init(files: [file]), onDismiss: {}, onInteraction: { _ in },
                openFile: { _ in Issue.record("Restricted preview reached external open") })
            await tray.openInDefaultApp()
            #expect(tray.openErrorMessage != nil)
            tray.tearDown()
        }
    }

    @Test("@spec IMAGE-1.14: While the native preview tray toolbar is visible, the application shall hide single-file navigation and keep available file selection, Open and Close controls legible and reachable in both wide and narrow panes.")
    func toolbarControlsFitNarrowAndWidePanes() throws {
        _ = NSApplication.shared
        let file = try FilePreviewFile(.init(filename: "long filename.html", bytes: Data()))
        let tray = NativeFilePreviewTray(preview: .init(files: [file, file]), onDismiss: {}, onInteraction: { _ in })
        defer { tray.tearDown() }
        for width in [180.0, 240, 320, 800] {
            tray.frame = NSRect(x: 0, y: 0, width: width, height: 240)
            tray.layoutSubtreeIfNeeded()
            for control in [tray.previous, tray.next, tray.picker, tray.open, tray.close] {
                #expect(control.frame.minX >= 0 && control.frame.maxX <= width)
                #expect(control.frame.minY >= 0 && control.frame.maxY <= tray.header.bounds.height)
            }
            #expect(tray.open.frame.width >= (width < 720 ? 24 : tray.open.intrinsicContentSize.width))
            #expect(!tray.picker.frame.intersects(tray.open.frame))
            #expect(!tray.picker.frame.intersects(tray.close.frame))
        }
    }

    @Test("Single-file previews omit disabled navigation and the file dropdown.")
    func singleFileCollapsesNavigation() throws {
        _ = NSApplication.shared
        let file = try FilePreviewFile(.init(filename: "only.html", bytes: Data()))
        let tray = NativeFilePreviewTray(preview: .init(files: [file]), onDismiss: {}, onInteraction: { _ in })
        defer { tray.tearDown() }
        tray.frame = NSRect(x: 0, y: 0, width: 800, height: 240)
        tray.layoutSubtreeIfNeeded()
        #expect(tray.previous.isHidden && tray.next.isHidden)
        #expect(tray.picker.isHidden)
        #expect(tray.header.frame.height == 36)
    }

    @Test("Files with identical names remain distinct menu choices in request order.")
    func duplicateFilenamesRemainSelectable() throws {
        _ = NSApplication.shared
        let files = try ["first", "second"].map { try FilePreviewFile(.init(filename: "report.html", bytes: Data($0.utf8))) }
        let tray = NativeFilePreviewTray(preview: .init(files: files), onDismiss: {}, onInteraction: { _ in })
        defer { tray.tearDown() }
        #expect(tray.picker.numberOfItems == 2)
        let menu = try #require(tray.picker.menu)
        try #require(menu.numberOfItems == 2)
        menu.performActionForItem(at: 1)
        #expect(tray.previewURL == files[1].url)
        #expect(tray.selectedIndex == 1)
    }

    @Test("@spec IMAGE-1.15: When the user selects Open from a native preview tray, the application shall open a permitted snapshot in its default application, block executable content and downloaded HTML, and display launch errors without dismissing the collection.")
    func opensSnapshotAndReportsLaunchErrors() async throws {
        let original = URL(fileURLWithPath: "/tmp/original-report.html")
        let file = try FilePreviewFile(.init(filename: "report.html", bytes: Data()), sourceURL: original)
        var opened: [URL] = []
        var shouldFail = true
        var dismissed = false
        let tray = NativeFilePreviewTray(preview: .init(files: [file]), onDismiss: { dismissed = true }, onInteraction: { _ in }, openFile: {
            opened.append($0)
            if shouldFail { throw CocoaError(.fileReadNoSuchFile) }
        })
        defer { tray.tearDown() }
        await tray.openInDefaultApp()
        #expect(opened == [file.url])
        #expect(tray.openErrorMessage != nil)
        #expect(!dismissed)
        shouldFail = false
        await tray.openInDefaultApp()
        #expect(tray.openErrorMessage == nil)
        await #expect(throws: FilePreviewExternalOpen.Failure.unavailable) {
            try await FilePreviewExternalOpen.open(URL(fileURLWithPath: "/tmp/" + UUID().uuidString))
        }
    }

    @Test("@spec PREVIEW-1.3: When a native file preview collection opens on macOS, the application shall use Quick Look for files without a selectable text renderer, navigate files in request order, reset selection on replacement, and retain its private snapshot files until the tray releases them.")
    func navigatesCollectionAndRetainsSnapshots() async throws {
        _ = NSApplication.shared
        let files = try ["one.tsv", "two.csv"].map {
            try FilePreviewFile(.init(filename: $0, bytes: Data("Preview".utf8)))
        }
        let urls = files.map(\.url)
        let tray = NativeFilePreviewTray(preview: .init(files: files), onDismiss: {}, onInteraction: { _ in })
        defer { tray.tearDown() }
        #expect(tray.quickLook.previewItem?.previewItemURL == urls[0])
        #expect(!tray.previous.isEnabled && tray.next.isEnabled)
        tray.nextFile()
        #expect(tray.selectedIndex == 1)
        #expect(tray.quickLook.previewItem?.previewItemURL == urls[1])
        #expect(tray.previous.isEnabled && !tray.next.isEnabled)
        tray.nextFile()
        #expect(tray.selectedIndex == 1)
        tray.previousFile()
        #expect(tray.selectedIndex == 0)
        let replacement = try FilePreviewFile(.init(filename: "new.csv", bytes: Data("new".utf8)))
        tray.update(.init(files: [replacement]))
        #expect(tray.selectedIndex == 0)
        #expect(tray.quickLook.previewItem?.previewItemURL == replacement.url)
        #expect(!tray.next.isEnabled)
        try await captureIfRequested()
    }

    @Test("@spec PREVIEW-1.4: When a preview file snapshot is released, the application shall remove its private temporary directory without deleting the original file.")
    func removesOnlySnapshotWhenReleased() throws {
        var file: FilePreviewFile? = try FilePreviewFile(.init(filename: "chart.html", bytes: Data("hello".utf8)))
        let url = try #require(file?.url)
        #expect(try Data(contentsOf: url) == Data("hello".utf8))
        file = nil
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    private func captureIfRequested() async throws {
        guard let directory = ProcessInfo.processInfo.environment["GRAFTTY_TEST_SCREENSHOT_DIR"] else { return }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let html = (try? Data(contentsOf: output.appendingPathComponent("explanation.html")))
            ?? Data("<h1>File previews</h1><p>Explain it visually with HTML, images, and documents in one Quick Look collection.</p>".utf8)
        let files = try ["explanation.html", "agent-visuals.html"].map {
            try FilePreviewFile(.init(filename: $0, bytes: html))
        }
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 900, height: 630),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let tray = NativeFilePreviewTray(preview: .init(files: files), onDismiss: {}, onInteraction: { _ in })
        window.title = "Graftty file previews"
        window.contentView = tray
        NSApp.setActivationPolicy(.regular)
        NSApp.finishLaunching()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        defer { tray.tearDown(); window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .seconds(3))
        window.displayIfNeeded()
        let bitmap = try #require(tray.bitmapImageRepForCachingDisplay(in: tray.bounds))
        tray.cacheDisplay(in: tray.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent("mac-preview.png"))
    }
}
