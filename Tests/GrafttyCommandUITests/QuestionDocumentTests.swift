import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

struct QuestionDocumentTests {
    @Test("@spec PREVIEW-2.19: When a mobile agent question has a linked document, names a preview file, or asks to review a preview, the application shall open the matching collection first and keep other questions directly accessible.")
    func questionsChooseEvidenceFromTheAskingPane() throws {
        let device = RemoteDeviceID(value: "phone")
        let stop = Date(timeIntervalSince1970: 100)
        let group = UUID()
        func file(_ name: String, pane: String = "agent", owner: RemoteDeviceID? = nil,
                  group: UUID? = nil, time: Double = 90) -> RemoteOpenOffer {
            RemoteOpenOffer(id: UUID(), filename: name, byteCount: 10, paneSessionName: pane, previewKind: "file",
                            previewOwnerDeviceID: owner, previewGroupID: group, createdAt: Date(timeIntervalSince1970: time))
        }
        let files = [file("one.html", group: group), file("two.html", group: group)]
        let latest = file("other.md", time: 95)
        let excluded = [file("two.html", pane: "peer"), file("two.html", owner: .init(value: "elsewhere")),
                        file("two.html", time: 105)]
        func match(_ question: String, background: String? = nil, paths: [String] = []) -> QuestionDocument? {
            QuestionDocument.match(in: files + [latest] + excluded, session: "agent", device: device,
                                  stoppedAt: stop, question: question, background: background, files: paths)
        }
        let named = try #require(match("Which layout?", paths: ["docs/two.html"]))
        #expect(named.collection.offers == files)
        #expect(named.index == 1)
        #expect(named.opensFirst)
        #expect(match("Approve two.html?") == named)
        #expect(match("Which layout?", background: "See two.html.") == named)
        let general = try #require(match("Which layout?", background: "Review the Preview."))
        #expect(general.collection.offers == [latest])
        #expect(general.opensFirst)
        #expect(match("Should I commit?")?.opensFirst == false)
        #expect(match("Approve new-two.html?")?.opensFirst == false)
        #expect(match("Approve two.html.bak?")?.opensFirst == false)
        #expect(match("Approve preview.html?")?.opensFirst == false)
        #expect(match("Build?", paths: ["Sources/App.swift"])?.opensFirst == false)
        #expect(QuestionDocument.match(in: excluded, session: "agent", device: device,
                                      stoppedAt: stop, question: "Preview?", background: nil, files: []) == nil)
    }

    private func context(files: [String]? = nil, linked: UUID?, need: String = "Which layout?",
                         routed: Bool = true) -> SidebarWorktreeContext {
        var recap = AttentionRecap(title: "Layout", completed: "Ready.", next: "Decide.", need: need)
        recap.files = files
        var stop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 100), recap: recap,
                                    paneSlotID: "slot")
        stop.questionPreviewID = linked
        return SidebarWorktreeContext(worktree: WorktreePanes(path: "/tree", displayName: "Layout", repoDisplayName: "App",
            displayBranch: "design", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "agent", title: "Claude", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "/tree", projectID: "app", paneIDs: routed ? ["agent": "slot"] : [:], unseenAgentStop: stop, lastAgentStop: stop)))
    }

    private func offer(_ name: String, group: UUID, pane: String = "agent", time: Double = 90) -> RemoteOpenOffer {
        RemoteOpenOffer(id: UUID(), filename: name, byteCount: 1, paneSessionName: pane, previewKind: "file",
                        previewGroupID: group, createdAt: Date(timeIntervalSinceReferenceDate: time))
    }

    /// Relays alias pane names, and a question's document is published after its stop.
    @Test func linkedDocumentNeedsNoOtherEvidence() throws {
        let group = UUID()
        let linked = [offer("Notes.md", group: group, pane: "alias", time: 101), offer("plan.md", group: group, pane: "alias", time: 101)]
        let newer = offer("newer.md", group: UUID())
        let context = context(files: ["docs/plan.md"], linked: group)
        #expect(QuestionDocument.hasReference(in: context))
        let match = try #require(QuestionDocument.match(in: linked + [newer], context: context, device: nil))
        #expect(match.collection.offers == linked)
        #expect(match.index == 1)
        #expect(match.opensFirst)

        let message = self.context(linked: group)
        #expect(QuestionDocument.hasReference(in: message))
        #expect(QuestionDocument.match(in: linked, context: message, device: nil)?.index == 0)
        #expect(!QuestionDocument.hasReference(in: self.context(linked: nil)))
        #expect(message.replacingWorktree(self.context(linked: nil).worktree).questionPreviewID == group)
    }

    @Test func unlistedDocumentFallsBackToFileNames() {
        let named = offer("plan.md", group: UUID())
        let context = context(files: ["plan.md"], linked: UUID())
        #expect(QuestionDocument.match(in: [named], context: context, device: nil)?.collection.offers == [named])
        #expect(QuestionDocument.match(in: [], context: context, device: nil) == nil)
    }

    /// A reconnecting host lists the question before its panes, and a closed pane never returns.
    @Test func linkedDocumentNeedsNoPaneRoute() {
        let group = UUID()
        let unrouted = context(files: ["plan.md"], linked: group, routed: false)
        #expect(unrouted.questionPaneID == nil)
        #expect(QuestionDocument.hasReference(in: unrouted))
        #expect(QuestionDocument.match(in: [offer("plan.md", group: group)], context: unrouted, device: nil)?.collection.id == group)
        #expect(QuestionDocument.match(in: [offer("plan.md", group: UUID())], context: unrouted, device: nil) == nil)
        #expect(!QuestionDocument.hasReference(in: context(files: ["plan.md"], linked: nil, routed: false)))
    }

    @Test func onlyTheLinkedDocumentReplacesTheOneShown() throws {
        let group = UUID()
        let older = offer("plan.md", group: UUID()), linked = offer("plan.md", group: group)
        let context = context(files: ["plan.md"], linked: group)
        let match = try #require(QuestionDocument.match(in: [older, linked], context: context, device: nil))
        #expect(match.replaces(older, for: context), "It opened before the host linked the document")
        #expect(!match.replaces(linked, for: context), "It is already on screen")
        #expect(match.replaces(linked.revised(byteCount: 2, contentRevision: 1), for: context))
        let unlinked = self.context(files: ["plan.md"], linked: nil)
        let named = try #require(QuestionDocument.match(in: [linked, older], context: unlinked, device: nil))
        #expect(!named.replaces(linked, for: unlinked), "A newer preview must not replace what the person is reading")
    }

    /// Quick Look on iPhone cannot show every source file that a question names.
    @Test func aFileTheDeviceCannotShowKeepsTheRest() throws {
        let group = UUID()
        let offers = ["Dockerfile", "notes.txt", "plan.md"].map { offer($0, group: group) }
        let files = offers.map { URL(fileURLWithPath: "/tmp/" + $0.filename) }
        func shown(_ named: String, canPreview: (URL) -> Bool) throws -> (names: [String], index: Int)? {
            let match = try #require(QuestionDocument.match(in: offers, context: context(files: [named], linked: group), device: nil))
            return match.showable(files, canPreview: canPreview).map { ($0.files.map(\.lastPathComponent), $0.index) }
        }
        let plan = try #require(try shown("docs/plan.md") { !$0.pathExtension.isEmpty })
        #expect(plan.names == ["notes.txt", "plan.md"] && plan.index == 1, "The question still opens on plan.md")
        #expect(try #require(try shown("Dockerfile") { !$0.pathExtension.isEmpty }).index == 0)
        #expect(try #require(try shown("docs/plan.md") { _ in true }).index == 2)
        #expect(try shown("docs/plan.md") { _ in false } == nil)
    }

    @Test func reportsEachUnreadableFileWithASharedName() {
        let context = context(files: ["app/README.md", "docs/README.md"], linked: UUID())
        #expect(QuestionDocument.missingFiles(in: ["README.md"], context: context) == ["README.md"])
        #expect(QuestionDocument.missingFiles(in: ["README.md", "README.md"], context: context).isEmpty)
    }

    @Test func reportsNamedFilesTheDocumentLacks() {
        let group = UUID()
        #expect(QuestionDocument.missingFiles(in: ["Plan.md"], context: context(files: ["docs/plan.md", "docs/missing.md"], linked: group))
            == ["missing.md"])
        #expect(QuestionDocument.missingFiles(in: ["Plan.md"], context: context(linked: group)).isEmpty)
    }

    @Test func homeOpensTheLinkedAttachmentWithoutListingTheLastMessage() throws {
        let group = UUID()
        let linked = offer("plan.md", group: group, pane: "alias")
        let newer = offer("plan.md", group: UUID())
        let named = context(files: ["plan.md"], linked: group)
        let reference = try #require(MobileHomePreviewReference.detect(in: named))
        #expect(reference.offer(in: [linked, newer], for: named) == linked)
        #expect(MobileHomePreviewReference.detect(in: context(linked: group)) { "Last message.md" } == nil)
    }
}
