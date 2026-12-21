import AppKit
import GrafttyKit
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import Graftty

@MainActor
@Suite(.serialized)
struct AddWorktreeSheetTests {
    @Test("@spec GIT-5.55: When the user expands Worktree options on Mac, the Add Worktree sheet shall grow to keep the prompt and creation controls visible, including when an image is attached.", arguments: [false, true])
    func expandingOptionsResizesSheet(existingBranch: Bool) async throws {
        _ = NSApplication.shared
        let draft = AddWorktreeFormController(initialWorktreeName: "")
        let branch = BranchPickerEntry(name: "feature", source: .local, lastCommitDate: .now, mountedWorktreePath: nil, pr: nil)
        if existingBranch { draft.carry(existingBranch: branch.name, entries: [branch]) }
        draft.agent.promptImages = [try #require(NSImage(systemSymbolName: "star", accessibilityDescription: nil)?.tiffRepresentation)]
        let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 800),
                                          styleMask: .titled, backing: .buffered, defer: false)
        var formHeight: CGFloat = 0
        let host = NSHostingView(rootView: Color.clear.sheet(isPresented: .constant(true)) {
            let form = AddWorktreeSheet(repoDisplayName: "Project", branchEntries: [branch],
                                        onSubmit: { _, _, _ in nil }, onCancel: {}, draft: draft)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { formHeight = $0 }
            // Reproduce a host that retains the sheet's initial fitted size.
            if #available(macOS 15, *), existingBranch {
                form.presentationSizing(.fitted)
            } else {
                form
            }
        })
        window.contentView = host
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
            window.contentView = nil
        }
        try await waitForSidebarLayout(host) {
            guard let sheet = window.attachedSheet, formHeight > 0 else { return nil as CGFloat? }
            return abs(sheet.contentLayoutRect.height - formHeight) <= 1 ? formHeight : nil
        }
        let sheet = try #require(window.attachedSheet)
        let collapsed = formHeight
        // The collapsed options row sits just above the action buttons.
        let point = NSPoint(x: sheet.contentLayoutRect.midX, y: 72)
        sheet.sendEvent(try .syntheticClick(.leftMouseDown, at: point, in: sheet))
        sheet.sendEvent(try .syntheticClick(.leftMouseUp, at: point, in: sheet))
        try await waitForSidebarLayout(host) {
            formHeight > collapsed && sheet.contentLayoutRect.height >= formHeight - 1 ? formHeight : nil
        }
        #expect(formHeight > collapsed)
        #expect(sheet.contentLayoutRect.height >= formHeight - 1)
    }
}
