import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI

@MainActor
extension View {
    /// Shows a worktree's waiting question beside its document in the worktree's preview
    /// window, which leaves the terminal visible and in control of the keyboard.
    /// `request` is nil for a worktree on this Mac.
    func worktreeQuestionPreview(_ context: SidebarWorktreeContext?, previewPath: String, actions: WorktreeContextActions?,
                                 request: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)?,
                                 inlinePane: PaneSlotID? = nil, resolveInlineWorktree: ((PaneSlotID) -> String?)? = nil,
                                 windows: FilePreviewWindows? = nil) -> some View {
        modifier(WorktreeQuestionPreview(context: context, previewPath: previewPath, actions: actions, request: request,
                                         inlinePane: inlinePane, resolveInlineWorktree: resolveInlineWorktree, windows: windows ?? .shared))
    }
}

private struct WorktreeQuestionPreview: ViewModifier {
    let context: SidebarWorktreeContext?
    let previewPath: String
    let actions: WorktreeContextActions?
    let request: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)?
    let inlinePane: PaneSlotID?
    let resolveInlineWorktree: ((PaneSlotID) -> String?)?
    @ObservedObject var windows: FilePreviewWindows
    @Environment(WorktreeDecisionStore.self) private var store: WorktreeDecisionStore?
    @State private var localStore = WorktreeDecisionStore()
    @State private var presentation = WorktreeDecisionPresentation()
    @State private var raised: WorktreeDecisionPresentation.Opening?

    private struct Work: Equatable {
        let path: String
        let opening: WorktreeDecisionPresentation.Opening
        /// The host links the document just after the question arrives.
        let document: UUID?
    }

    private var work: Work? {
        guard let opening = presentation.opening, let context else { return nil }
        return Work(path: previewPath, opening: opening, document: context.questionPreviewID)
    }

    /// The document of a question that arrived during this visit, or that was closed, is on screen.
    private var documentIsOpen: Bool {
        guard let context, context.questionIsStoppedTurn, let document = context.questionPreviewID else { return false }
        return windows.question(for: previewPath) == nil && windows.selectedEntry(for: previewPath)?.id == document
    }

    func body(content: Content) -> some View {
        content
            .worktreeDecisionTracking(context, presentation: presentation)
            .task(id: work.map { _ in previewPath }) {
                guard work != nil else { return }
                // The toolbar's preview button shares this poll. Joining it lists the documents at once.
                let request = previewRequest
                await windows.offerPolls.watch(previewPath) { try ResourceOfferPolls.offers(in: await request(.list)) }
            }
            .task(id: work) {
                if let work, let context { await open(context, for: work.opening) }
            }
            .onChange(of: documentIsOpen, initial: true) { _, open in
                guard open, let context, let entry = windows.selectedEntry(for: previewPath) else { return }
                let shown = RemoteOpenOffer.previewCollections(in: windows.offerPolls.snapshot(for: previewPath)?.offers ?? [])
                    .first { $0.id == entry.id }
                setQuestion(context, missing: shown.map { QuestionDocument.missingFiles(in: $0, context: context) } ?? [])
            }
    }

    private var previewRequest: (RemoteOpenRequest) async throws -> RemoteOpenResponse {
        request ?? RemoteOpenStore.previewRequest(worktree: previewPath)
    }

    private func setQuestion(_ context: SidebarWorktreeContext, missing: [String], placeholder: UUID? = nil) {
        windows.setQuestion(PreviewQuestion(context: context, actions: actions, store: store ?? localStore, missingFiles: missing,
                                            placeholderID: placeholder, onClose: { [presentation] in presentation.close(context) }),
                            for: previewPath)
    }

    private func open(_ context: SidebarWorktreeContext, for opening: WorktreeDecisionPresentation.Opening) async {
        let path = previewPath, windows = self.windows
        /// The stand-in now on screen, until the person picks another file.
        var placeholder: UUID?
        if let shown = windows.question(for: path), windows.window(for: path) != nil,
           shown.context.questionOccurrence == context.questionOccurrence {
            if opening.byUser, raised != opening { windows.raise(worktreePath: path) }
            raised = opening
            guard shown.placeholderID != nil, windows.selectedEntry(for: path)?.id == shown.placeholderID else { return }
            placeholder = shown.placeholderID
        }
        raised = opening
        let hasReference = QuestionDocument.hasReference(in: context)
        let deadline = ContinuousClock.now + (hasReference ? .seconds(1) : .zero)
        // A cached listing can predate the question, so only a linked document counts from it.
        let cached = windows.offerPolls.snapshot(for: path)?.responses
        var failed: Int?
        while !Task.isCancelled {
            if let snapshot = windows.offerPolls.snapshot(for: path), snapshot.responses != failed,
               let match = QuestionDocument.match(in: snapshot.offers, context: context, device: nil), match.opensFirst,
               match.collection.id == context.questionPreviewID || snapshot.responses != cached {
                do {
                    let entry = try await windows.entry(for: match.collection, worktreePath: path, pane: inlinePane ?? PaneSlotID(),
                                                        initialIndex: match.index, request: previewRequest)
                    try Task.checkCancellation()
                    if placeholder != nil, windows.selectedEntry(for: path)?.id != placeholder { return }
                    setQuestion(context, missing: QuestionDocument.missingFiles(in: match.collection, context: context))
                    if placeholder == nil { show(entry, activate: opening.byUser) } else { windows.select(entry) }
                    return
                } catch {
                    if Task.isCancelled { return }
                    failed = snapshot.responses // Try again after another listing.
                }
            }
            if placeholder == nil, failed != nil || ContinuousClock.now >= deadline {
                guard let entry = Self.placeholder(for: context, pane: inlinePane ?? PaneSlotID(), worktreePath: path) else { return }
                setQuestion(context, missing: context.questionFiles.map { ($0 as NSString).lastPathComponent }, placeholder: entry.id)
                show(entry, activate: opening.byUser)
                placeholder = entry.id
            }
            if let placeholder {
                guard hasReference, windows.selectedEntry(for: path)?.id == placeholder else { return }
            }
            try? await Task.sleep(for: .milliseconds(placeholder == nil ? 50 : 250))
        }
    }

    private func show(_ entry: FilePreviewHistory.Entry, activate: Bool) {
        windows.show(entry, activate: activate, inlinePane: inlinePane, resolveInlineWorktree: resolveInlineWorktree, catalogRequest: request)
    }

    /// Without a document, the agent's background is the thing to read. It is not a preview
    /// the agent made, so it stays out of the history.
    private static func placeholder(for context: SidebarWorktreeContext, pane: PaneSlotID, worktreePath: String) -> FilePreviewHistory.Entry? {
        let text = context.questionCatchUp ?? context.question ?? ""
        guard let file = try? FilePreviewFile(.init(filename: "Question.md", bytes: Data(text.utf8))) else { return nil }
        return .init(preview: .init(files: [file]), pane: pane, worktreePath: worktreePath)
    }
}
