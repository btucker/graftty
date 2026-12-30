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

    private func context(_ need: String = "Approve this design?", at seconds: Double = 100, files: [String]? = nil,
                         linked: UUID? = nil, path: String = "/a", routed: Bool = true) -> SidebarWorktreeContext {
        var recap = AttentionRecap(title: "Design", completed: "Ready.", next: "Build.", need: need)
        recap.options = [.init(label: "Approve", suggested: true), .init(label: "Change it")]
        recap.files = files
        recap.catchUp = "The draft is ready to read."
        var stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: seconds), recap: recap,
                                    paneSlotID: "slot")
        stop.questionPreviewID = linked
        return SidebarWorktreeContext(worktree: WorktreePanes(path: path, displayName: "a", repoDisplayName: "App",
            displayBranch: "a", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "agent", title: "Claude", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: path, projectID: "app", paneIDs: routed ? ["agent": "slot"] : [:], unseenAgentStop: stop, lastAgentStop: stop)))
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
        func current() -> NativeFilePreviewTray? { views(NativeFilePreviewTray.self, in: window.contentView).first }
        try await settle(window, "The document appears") { current() != nil }
        return try #require(current())
    }

    /// SwiftUI can take several passes to lay out the panel and the document around it.
    private func settle(_ window: NSWindow, _ comment: Comment, _ ready: () -> Bool) async throws {
        try await wait(comment) {
            window.contentView?.layoutSubtreeIfNeeded()
            return ready()
        }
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
        try await settle(window, "The document fills the window") { tray.quickLook.frame.width == 900 }

        store.model(for: context())?.edit("A reply I started on the card")
        windows.setQuestion(question(), for: "/a")
        try await settle(window, "The panel sits beside the document and shows the draft") {
            tray.documentInsets == .init(trailing: 300, bottom: 0) && tray.quickLook.frame.width == 600
                && views(NSTextField.self, in: window.contentView).contains { $0.stringValue == "A reply I started on the card" }
        }
        #expect(try await self.tray(in: window) === tray, "Adding the panel must not reload the document")
        #expect(tray.header.frame.width == 900)

        window.setContentSize(NSSize(width: 600, height: 600))
        try await settle(window, "The panel moves below the document") {
            tray.documentInsets.trailing == 0 && tray.documentInsets.bottom > 100
                && tray.quickLook.frame.minY == tray.documentInsets.bottom
        }
        #expect(tray.documentInsets.bottom <= 360)
        #expect(try await self.tray(in: window) === tray, "Moving the panel must not reload the document")

        windows.show(try entry("second.txt"), activate: false)
        #expect(windows.question(for: "/a") != nil)
        #expect(try await self.tray(in: window) === tray)
        windows.setQuestion(nil, for: "/a")
        try await settle(window, "The document gets its space back") { tray.documentInsets == .init(trailing: 0, bottom: 0) }
        #expect(try await self.tray(in: window) === tray)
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

    // MARK: Opening from a worktree

    @MainActor
    fileprivate final class Library {
        var offers: [RemoteOpenOffer] = []
        var failsReads = false
        var holdsReads = false
        var holdsList = false
        private(set) var isReading = false
        private var bytes: [UUID: Data] = [:]

        func add(_ names: [String], group: UUID, at seconds: Double = 101) {
            for name in names {
                let data = Data(("Contents of " + name).utf8)
                let offer = RemoteOpenOffer(id: UUID(), filename: name, byteCount: data.count, paneSessionName: "agent",
                                            previewKind: "file", previewGroupID: group, createdAt: Date(timeIntervalSinceReferenceDate: seconds))
                offers.append(offer)
                bytes[offer.id] = data
            }
        }

        func respond(_ request: RemoteOpenRequest) async throws -> RemoteOpenResponse {
            switch request {
            case .list:
                while holdsList { try await Task.sleep(for: .milliseconds(5)) }
                return .offers(offers)
            case .read(let id, let offset):
                isReading = true
                while holdsReads { try await Task.sleep(for: .milliseconds(5)) }
                guard !failsReads, let data = bytes[id] else { throw RemoteOpenStore.Failure.invalidFile }
                return .chunk(data.dropFirst(offset))
            default: throw RemoteOpenStore.Failure.invalidFile
            }
        }
    }

    @MainActor @Observable
    fileprivate final class Workspace {
        var context: SidebarWorktreeContext?
        var path = "/a"
        var actions = WorktreeContextActions(openWorktree: { _, _ in false }, answerQuestion: { _ in nil })
        @ObservationIgnored var presentation: WorktreeDecisionPresentation?
        init(_ context: SidebarWorktreeContext?) { self.context = context }
    }

    fileprivate struct WorkspaceProbe: View {
        let workspace: Workspace
        @Environment(WorktreeDecisionPresentation.self) private var presentation: WorktreeDecisionPresentation?
        var body: some View { Color.clear.onAppear { workspace.presentation = presentation } }
    }

    fileprivate struct WorkspaceRoot: View {
        let workspace: Workspace
        let library: Library
        let windows: FilePreviewWindows
        var body: some View {
            WorkspaceProbe(workspace: workspace)
                .worktreeQuestionPreview(workspace.context, previewPath: workspace.path, actions: workspace.actions,
                                         request: { try await library.respond($0) }, windows: windows)
        }
    }

    private func mount(_ workspace: Workspace, _ library: Library, _ windows: FilePreviewWindows) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 300, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WorkspaceRoot(workspace: workspace, library: library, windows: windows).environment(store))
        window.orderFront(nil)
        return window
    }

    private func wait(_ comment: Comment, _ ready: () -> Bool) async throws {
        for _ in 0..<300 where !ready() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(ready(), comment)
    }

    private func title(_ windows: FilePreviewWindows, _ path: String = "/a") -> String? {
        windows.selectedEntry(for: path)?.preview.filename
    }

    @Test func enteringOpensTheLinkedDocumentOnce() async throws {
        let windows = makeWindows(), library = Library(), group = UUID()
        library.add(["Notes.md", "plan.md"], group: group)
        let workspace = Workspace(context(files: ["docs/plan.md", "docs/missing.md"], linked: group))
        let terminal = mount(workspace, library, windows)
        defer { terminal.close(); windows.closeAll() }
        try await wait("The question opens its document") { windows.question(for: "/a") != nil && windows.window(for: "/a") != nil }
        let preview = try #require(windows.window(for: "/a"))
        #expect(!preview.isKeyWindow, "Opening by itself must leave the keyboard in the terminal")
        #expect(windows.selectedEntry(for: "/a")?.id == group)
        #expect(windows.question(for: "/a")?.missingFiles == ["missing.md"])
        #expect(try await tray(in: preview).selectedIndex == 1, "The named file shows first")

        // Closing leaves the question waiting, and coming back does not reopen it.
        preview.close()
        workspace.context = nil
        try await Task.sleep(for: .milliseconds(100))
        workspace.context = context(files: ["docs/plan.md"], linked: group)
        try await Task.sleep(for: .milliseconds(300))
        #expect(windows.window(for: "/a") == nil)

        workspace.presentation?.show()
        try await wait("The banner reopens it") { windows.question(for: "/a") != nil && windows.window(for: "/a") != nil }
        windows.window(for: "/a")?.close()
        store.openFromSidebar(try #require(workspace.context?.questionItem))
        try await wait("The sidebar reopens it") { windows.question(for: "/a") != nil && windows.window(for: "/a") != nil }
    }

    @Test func arrivalsWaitUnlessTheirDocumentIsOpen() async throws {
        let windows = makeWindows(), library = Library(), group = UUID()
        library.add(["plan.md"], group: group)
        let workspace = Workspace(nil)
        workspace.context = SidebarWorktreeContext(worktree: context().worktree, isViewed: { _ in true })
        try #require(workspace.context?.question == nil)
        let terminal = mount(workspace, library, windows)
        defer { terminal.close(); windows.closeAll() }
        try await wait("The visit starts before the question arrives") { workspace.presentation != nil }
        workspace.context = context(linked: group)
        try await Task.sleep(for: .milliseconds(300))
        #expect(windows.window(for: "/a") == nil)

        let files = [try FilePreviewFile(.init(filename: "plan.md", bytes: Data("Plan".utf8)))]
        windows.show(history.record(files: files, pane: PaneSlotID(), worktreePath: "/a", id: group), activate: false)
        try await wait("An open document gains the question") { windows.question(for: "/a") != nil }
    }

    @Test func questionsWithoutAReadableDocumentStillOpen() async throws {
        let windows = makeWindows(), library = Library(), group = UUID()
        let workspace = Workspace(context(files: ["plan.md"], linked: group))
        let terminal = mount(workspace, library, windows)
        defer { terminal.close(); windows.closeAll() }
        try await wait("Nothing arrived, so the question is the document") { title(windows) == "Question.md" }
        try await wait("The listing lacks the file") { windows.question(for: "/a")?.missingFiles == ["plan.md"] }
        let shown = try #require(windows.selectedEntry(for: "/a")?.preview.files.first?.url)
        #expect(try String(contentsOf: shown, encoding: .utf8) == "The draft is ready to read.")
        #expect(history.entries.isEmpty)

        library.add(["plan.md"], group: group)
        try await wait("The linked document replaces it when it arrives") { title(windows) == "plan.md" }
        #expect(windows.question(for: "/a")?.missingFiles == [])
    }

    @Test func aFailedDownloadStillShowsTheQuestion() async throws {
        let windows = makeWindows(), library = Library(), group = UUID()
        library.add(["plan.md"], group: group)
        library.failsReads = true
        let workspace = Workspace(context(linked: group))
        let terminal = mount(workspace, library, windows)
        defer { terminal.close(); windows.closeAll() }
        try await wait("The question opens on its own") { title(windows) == "Question.md" && windows.question(for: "/a") != nil }
    }

    /// A person can open the question before the host links its document.
    @Test(arguments: [false, true])
    func theLinkedDocumentReplacesAnEarlierVersion(picksAnother: Bool) async throws {
        let windows = makeWindows(), library = Library(), older = UUID(), group = UUID()
        library.add(["plan.md"], group: older, at: 90)
        let workspace = Workspace(context(files: ["plan.md"]))
        let terminal = mount(workspace, library, windows)
        defer { terminal.close(); windows.closeAll() }
        try await wait("The earlier version opens") { windows.selectedEntry(for: "/a")?.id == older }
        if picksAnother { windows.show(try entry("other.txt"), activate: false) }

        library.add(["plan.md"], group: group)
        workspace.context = context(files: ["plan.md"], linked: group)
        if picksAnother {
            // Long enough for the shared poll to list the linked document.
            try await Task.sleep(for: .seconds(ResourceOfferPolls.interval + 0.5))
            #expect(title(windows) == "other.txt", "A late link must not replace a file the person chose")
        } else {
            try await wait("The linked version replaces it") { windows.selectedEntry(for: "/a")?.id == group }
        }
        #expect(windows.question(for: "/a") != nil)
    }

    @Test func aSlowListingDoesNotCallFilesMissing() async throws {
        let windows = makeWindows(), library = Library(), group = UUID()
        library.holdsList = true
        let workspace = Workspace(context(files: ["plan.md"], linked: group))
        let terminal = mount(workspace, library, windows)
        defer { library.holdsList = false; terminal.close(); windows.closeAll() }
        try await wait("The question does not wait for the listing") {
            title(windows) == "Question.md" && windows.question(for: "/a") != nil
        }
        #expect(windows.question(for: "/a")?.missingFiles == [], "Nothing has said the file is missing")
        library.holdsList = false
        try await wait("The listing lacks the file") { windows.question(for: "/a")?.missingFiles == ["plan.md"] }
        #expect(title(windows) == "Question.md")
    }

    @Test func aSlowDownloadShowsTheQuestionFirst() async throws {
        let windows = makeWindows(), library = Library(), group = UUID()
        library.add(["plan.md"], group: group)
        library.holdsReads = true
        let workspace = Workspace(context(files: ["plan.md"], linked: group))
        let terminal = mount(workspace, library, windows)
        defer { library.holdsReads = false; terminal.close(); windows.closeAll() }
        try await wait("The question does not wait for its document") {
            title(windows) == "Question.md" && windows.question(for: "/a") != nil
        }
        #expect(library.isReading)
        #expect(windows.question(for: "/a")?.missingFiles == [], "A file still downloading is not missing")
        library.holdsReads = false
        try await wait("The document replaces the stand-in") { title(windows) == "plan.md" }
    }

    /// The host can restore the asking pane's route during a download.
    @Test func aDownloadKeepsTheQuestionsNewestDetails() async throws {
        let windows = makeWindows(), library = Library(), group = UUID()
        let workspace = Workspace(context(files: ["plan.md"], linked: group, routed: false))
        let terminal = mount(workspace, library, windows)
        defer { library.holdsReads = false; terminal.close(); windows.closeAll() }
        try await wait("The question opens on its own") { title(windows) == "Question.md" }
        library.holdsReads = true
        library.add(["plan.md"], group: group)
        try await wait("The download starts") { library.isReading }
        windows.refreshQuestions { _ in context(files: ["plan.md"], linked: group) }
        library.holdsReads = false
        try await wait("The document arrives") { title(windows) == "plan.md" }
        #expect(windows.question(for: "/a")?.context.questionPaneID == "agent")
    }

    @Test func anOpenDocumentStillNamesMissingFiles() async throws {
        let windows = makeWindows(), group = UUID()
        let workspace = Workspace(SidebarWorktreeContext(worktree: context().worktree, isViewed: { _ in true }))
        let terminal = mount(workspace, Library(), windows)
        defer { terminal.close(); windows.closeAll() }
        try await wait("The visit starts before the question arrives") { workspace.presentation != nil }
        let files = [try FilePreviewFile(.init(filename: "plan.md", bytes: Data("Plan".utf8)))]
        windows.show(history.record(files: files, pane: PaneSlotID(), worktreePath: "/a", id: group), activate: false)
        // The shared listing has not caught up with this preview.
        workspace.context = context(files: ["docs/plan.md", "docs/missing.md"], linked: group)
        try await wait("The open document gains the question") { windows.question(for: "/a") != nil }
        #expect(windows.question(for: "/a")?.missingFiles == ["missing.md"])
    }

    @Test func hidingAndRestoringKeepsTheAnswerPanel() async throws {
        let windows = makeWindows()
        let workspace = Workspace(context())
        let terminal = mount(workspace, Library(), windows)
        defer { terminal.close(); windows.closeAll() }
        try await wait("The question is its own document") { title(windows) == "Question.md" }
        let standIn = try #require(windows.selectedEntry(for: "/a"))
        windows.hide(standIn, inlinePane: nil)
        #expect(windows.question(for: "/a") == nil && windows.window(for: "/a") == nil)
        #expect(windows.restoreHidden(for: "/a", inlinePane: nil, resolveWorktree: nil))
        #expect(windows.selectedEntry(for: "/a")?.id == standIn.id)
        #expect(windows.question(for: "/a")?.context.question == "Approve this design?")

        // A question that ended while hidden does not return with its document.
        #expect(windows.followedQuestions.keys.sorted() == ["/a"])
        windows.hide(standIn, inlinePane: nil)
        #expect(windows.followedQuestions.keys.sorted() == ["/a"])
        windows.refreshQuestions { _ in nil }
        #expect(windows.restoreHidden(for: "/a", inlinePane: nil, resolveWorktree: nil))
        #expect(windows.question(for: "/a") == nil)

        // Nor does another document bring one back.
        windows.setQuestion(question(), for: "/a")
        windows.hide(standIn, inlinePane: nil)
        windows.show(try entry("other.txt"), activate: false)
        #expect(windows.question(for: "/a") == nil)
    }

    @Test("@spec CONTEXT-131: When a question is answered, superseded or dismissed while its Mac preview window is open, the application shall close that window, whichever worktree is selected, and keep its previewed document in the history.")
    func finishedQuestionsCloseTheirWindow() async throws {
        let windows = makeWindows(), library = Library(), group = UUID()
        library.add(["plan.md"], group: group)
        let workspace = Workspace(context(linked: group))
        var sent: [String: AttentionAnswer] = [:]
        workspace.actions = WorktreeContextActions(openWorktree: { _, _ in false }, answerQuestion: { sent["a"] = $0; return nil })
        let terminal = mount(workspace, library, windows)
        defer { terminal.close(); windows.closeAll() }
        try await wait("The question opens") { windows.question(for: "/a") != nil && title(windows) == "plan.md" }

        // Another worktree is selected, through another host's actions.
        workspace.actions = WorktreeContextActions(openWorktree: { _, _ in false }, answerQuestion: { sent["b"] = $0; return nil })
        workspace.path = "/b"
        workspace.context = SidebarWorktreeContext(worktree: context(path: "/b").worktree, isViewed: { _ in true })
        try await Task.sleep(for: .milliseconds(100))
        let question = try #require(windows.question(for: "/a"))
        let ask = WorktreeContextAsk.Affordances(question.context, canSend: true)
        let model = try #require(question.store.model(for: question.context))
        await model.send("Approve", to: try #require(ask.target), using: try #require(question.actions?.answerQuestion))
        #expect(sent.keys.sorted() == ["a"])
        #expect(sent["a"]?.worktree.path == "/a")
        #expect(sent["a"]?.occurrence == question.context.questionOccurrence)

        windows.refreshQuestions { $0 == "/a" ? context(linked: group) : nil }
        #expect(windows.question(for: "/a") != nil, "Sent stays until the agent resumes")
        windows.refreshQuestions { _ in context("A newer question?", at: 200) }
        #expect(windows.question(for: "/a") == nil)
        #expect(windows.window(for: "/a") == nil)
        #expect(history.entries(for: "/a").map(\.id) == [group])

        var closes = 0
        windows.show(try entry("design.txt"), activate: false)
        windows.show(try entry("other.txt", path: "/c"), activate: false)
        var ended = self.question { closes += 1 }
        ended.placeholderID = windows.selectedEntry(for: "/a")?.id
        windows.setQuestion(ended, for: "/a")
        windows.refreshQuestions { _ in nil }
        #expect(windows.question(for: "/a") == nil)
        #expect(windows.window(for: "/a") == nil)
        #expect(closes == 0, "The person did not close this question")
        #expect(windows.window(for: "/c") != nil, "A window without a question stays open")
    }

    @Test("@spec CONTEXT-132: If a question ends while its Mac preview window holds an unsent typed reply or shows a different document, then the application shall remove the answer panel and keep the window open.")
    func endedQuestionsKeepAWindowInUse() throws {
        let windows = makeWindows()
        defer { windows.closeAll() }
        windows.show(try entry("design.txt"), activate: false)
        var question = self.question()
        question.placeholderID = windows.selectedEntry(for: "/a")?.id
        let model = try #require(store.model(for: question.context))
        model.edit("Half a rep")
        windows.setQuestion(question, for: "/a")
        windows.refreshQuestions { _ in nil }
        #expect(windows.question(for: "/a") == nil)
        #expect(windows.window(for: "/a") != nil, "Closing would send the next keystrokes to the terminal")

        model.edit("")
        windows.setQuestion(question, for: "/a")
        windows.show(try entry("report.txt"), activate: false)
        windows.refreshQuestions { _ in nil }
        #expect(windows.question(for: "/a") == nil)
        #expect(windows.selectedEntry(for: "/a")?.preview.filename == "report.txt")
    }
}
