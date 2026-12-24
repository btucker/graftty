import AppKit
import GrafttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyCommandUI

@MainActor
struct FilePreviewQuestionTests {
    private let history = FilePreviewHistory()
    private let store = WorktreeDecisionStore()

    private func entry(_ name: String, path: String = "/a") throws -> FilePreviewHistory.Entry {
        history.record(files: [try FilePreviewFile(.init(filename: name, bytes: Data(name.utf8)))], pane: PaneSlotID(), worktreePath: path)
    }

    private func makeWindows() -> FilePreviewWindows {
        _ = NSApplication.shared
        return FilePreviewWindows(history: history, inline: ImagePreviewStore(), windowAnimationBehavior: .none)
    }

    private func context(_ need: String = "Approve this design?", at seconds: Double = 100) -> SidebarWorktreeContext {
        var recap = AttentionRecap(title: "Design", completed: "Ready.", next: "Build.", need: need)
        recap.options = [.init(label: "Approve", suggested: true), .init(label: "Change it")]
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: seconds), recap: recap,
                                    paneSlotID: "slot")
        return SidebarWorktreeContext(worktree: WorktreePanes(path: "/a", displayName: "a", repoDisplayName: "App",
            displayBranch: "a", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "agent", title: "Claude", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "/a", projectID: "app", paneIDs: ["agent": "slot"], unseenAgentStop: stop, lastAgentStop: stop)))
    }

    private func question(missing: [String] = [], onClose: @escaping () -> Void = {}) -> PreviewQuestion {
        PreviewQuestion(context: context(), actions: WorktreeContextActions(openWorktree: { _, _ in false }, answerQuestion: { _ in nil }),
                        store: store, missingFiles: missing, onClose: onClose)
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func tray(in window: NSWindow) async throws -> NativeFilePreviewTray {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(views(NativeFilePreviewTray.self, in: window.contentView).first)
    }

    @Test("@spec PREVIEW-1.36: While a worktree question is waiting, its Mac preview window shall show the question, choices, reply field and Send beside the document, or below it when the window is narrower than 640 points, and keep them in place while the user changes files.")
    func answersBesideTheDocument() async throws {
        #expect(!PreviewQuestionLayout.isSideBySide(width: 639))
        #expect(PreviewQuestionLayout.isSideBySide(width: 640))
        let windows = makeWindows()
        defer { windows.closeAll() }
        windows.show(try entry("design.txt"), activate: false)
        let window = try #require(windows.window(for: "/a"))
        window.setContentSize(NSSize(width: 900, height: 600))
        let tray = try await tray(in: window)
        #expect(tray.documentInsets == .init(trailing: 0, bottom: 0))
        #expect(tray.quickLook.frame.width == 900)

        store.model(for: context())?.edit("A reply I started on the card")
        windows.setQuestion(question(), for: "/a")
        #expect(try await self.tray(in: window) === tray, "Adding the panel must not reload the document")
        #expect(tray.documentInsets == .init(trailing: 300, bottom: 0))
        #expect(tray.quickLook.frame.width == 600)
        #expect(tray.header.frame.width == 900)
        #expect(views(NSTextField.self, in: window.contentView).contains { $0.stringValue == "A reply I started on the card" })

        window.setContentSize(NSSize(width: 600, height: 600))
        #expect(try await self.tray(in: window) === tray, "Moving the panel must not reload the document")
        #expect(tray.documentInsets.trailing == 0)
        #expect(tray.documentInsets.bottom > 100 && tray.documentInsets.bottom <= 360)
        #expect(tray.quickLook.frame.minY == tray.documentInsets.bottom)

        windows.show(try entry("second.txt"), activate: false)
        #expect(windows.question(for: "/a") != nil)
        #expect(try await self.tray(in: window) === tray)
        windows.setQuestion(nil, for: "/a")
        #expect(try await self.tray(in: window) === tray)
        #expect(tray.documentInsets == .init(trailing: 0, bottom: 0))
        #expect(windows.selectedEntry(for: "/a")?.preview.files.first?.url.lastPathComponent == "second.txt")
    }

    @Test func closingTheWindowClosesItsQuestionOnce() throws {
        let windows = makeWindows()
        defer { windows.closeAll() }
        var closes = 0
        windows.show(try entry("design.txt"), activate: false)
        windows.setQuestion(question { closes += 1 }, for: "/a")
        windows.window(for: "/a")?.close()
        #expect(closes == 1)
        #expect(windows.question(for: "/a") == nil)

        windows.show(try entry("design.txt"), activate: false)
        windows.setQuestion(question { closes += 1 }, for: "/a")
        windows.setQuestion(nil, for: "/a")
        windows.window(for: "/a")?.close()
        #expect(closes == 1, "An answered question was not closed by the person")
    }

    @Test("@spec PREVIEW-1.37: If a file named by a question cannot be previewed, then the Mac preview window shall name that file and keep the question answerable.")
    func namesUnavailableFiles() {
        #expect(WorktreeQuestionPanel.missingFilesMessage([]) == nil)
        #expect(WorktreeQuestionPanel.missingFilesMessage(["missing.md"]) == "Couldn't open missing.md.")
        #expect(WorktreeQuestionPanel.missingFilesMessage(["a.md", "b.md"]) == "Couldn't open a.md and b.md.")
        func height(_ missing: [String]) -> CGFloat {
            NSHostingView(rootView: WorktreeQuestionPanel(context: context(), missingFiles: missing).content.frame(width: 300)
                .environment(\.worktreeContextActions, question().actions).environment(store)).fittingSize.height
        }
        #expect(height(["missing.md"]) > height([]) + 10, "The panel shows the message above the question")
    }
}
