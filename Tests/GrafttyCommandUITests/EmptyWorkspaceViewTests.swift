#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct EmptyWorkspaceViewTests {
    @Test("@spec LAYOUT-2.350: While no worktree is selected on Mac, the application shall offer an Add Project button in the main area, and while there is no project it shall also say in one sentence what a worktree is for.")
    func offersAddProjectInTheMainArea() async throws {
        for hasProjects in [false, true] {
            var added = 0
            let hosted = host(EmptyWorkspaceView(hasProjects: hasProjects, onAddProject: { added += 1 }, onAddPath: { _ in }))
            defer { hosted.window.close() }
            try await Task.sleep(for: .milliseconds(50))
            #expect(accessibilityPress("workspace.empty.addProject", in: hosted.view))
            #expect(added == 1)
            #expect(accessibilityContainsText("own branch", in: hosted.view) == !hasProjects)
        }
    }

    @Test("@spec LAYOUT-2.351: When the user drops folders on the main area while no worktree is selected on Mac, the application shall add each folder as a project and ignore dropped files.")
    func dropAcceptsFoldersOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-drop-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: file)
        let link = root.appendingPathComponent("linked-project")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let urls = [folder, link, file, try #require(URL(string: "https://example.com/project"))]
        #expect(EmptyWorkspaceView.folders(in: urls) == [folder.path, link.path])
    }

    private func host(_ view: some View) -> (window: NSWindow, view: NSView) {
        let hosting = NSHostingView(rootView: view.frame(width: 700, height: 500).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 700, height: 500),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }
}
#endif
