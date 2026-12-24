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
                // The shared listing can still predate a document opened moments ago.
                let filenames = entry.preview.files.map(\.url.lastPathComponent)
                setQuestion(context, missing: QuestionDocument.missingFiles(in: filenames, context: context))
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
        /// The entry that the question's document replaces, until the person picks another file.
        var placeholder: UUID?
        /// The stand-in is up, but no listing has said whether the named files arrived.
        var awaitsListing = false
        if var shown = windows.question(for: path), windows.window(for: path) != nil,
           shown.context.questionOccurrence == context.questionOccurrence {
            shown.context = context
            windows.setQuestion(shown, for: path)
            if opening.byUser, raised != opening { windows.raise(worktreePath: path) }
            raised = opening
            guard shown.placeholderID != nil, windows.selectedEntry(for: path)?.id == shown.placeholderID else { return }
            placeholder = shown.placeholderID
            awaitsListing = shown.missingFiles.isEmpty && windows.selectedEntry(for: path)?.preview.filename == Self.standInName
        }
        raised = opening
        /// `refreshQuestions` keeps an open question's details current while this waits.
        func latest() -> SidebarWorktreeContext {
            guard let shown = windows.question(for: path)?.context,
                  shown.questionOccurrence == context.questionOccurrence else { return context }
            return shown
        }
        let linked = context.questionPreviewID
        let hasReference = QuestionDocument.hasReference(in: context)
        let deadline = ContinuousClock.now + (hasReference ? .seconds(1) : .zero)
        // A cached listing can predate the question, so only a linked document counts from it.
        let cached = windows.offerPolls.snapshot(for: path)?.responses
        var failed: Int?
        while !Task.isCancelled {
            let snapshot = windows.offerPolls.snapshot(for: path)
            let listed = snapshot != nil && snapshot?.responses != cached
            if let snapshot, snapshot.responses != failed,
               let match = QuestionDocument.match(in: snapshot.offers, context: latest(), device: nil), match.opensFirst,
               match.collection.id == linked || listed {
                if match.collection.id == placeholder {
                    // Already on screen, so only a linked document is worth waiting for.
                    guard linked != nil else { return }
                } else {
                    // A slow download must not hold back the question.
                    let standIn = placeholder != nil ? nil : Task { () -> UUID? in
                        try? await Task.sleep(until: deadline, clock: .continuous)
                        return Task.isCancelled ? nil : showStandIn(for: context, missing: [], activate: opening.byUser)
                    }
                    let entry = try? await withTaskCancellationHandler {
                        try await windows.entry(for: match.collection, worktreePath: path, pane: inlinePane ?? PaneSlotID(),
                                                initialIndex: match.index, request: previewRequest)
                    } onCancel: { standIn?.cancel() }
                    standIn?.cancel()
                    if let shown = await standIn?.value ?? nil { placeholder = shown }
                    if Task.isCancelled { return }
                    if let placeholder, windows.selectedEntry(for: path)?.id != placeholder { return }
                    if let entry {
                        setQuestion(latest(), missing: QuestionDocument.missingFiles(in: match.collection.offers.map(\.filename), context: context),
                                    placeholder: entry.id == linked ? nil : entry.id)
                        if placeholder == nil { show(entry, activate: opening.byUser) } else { windows.select(entry) }
                        return
                    }
                    failed = snapshot.responses // Try again after another listing.
                    awaitsListing = false
                    if let placeholder {
                        setQuestion(latest(), missing: QuestionDocument.missingFiles(in: [], context: context), placeholder: placeholder)
                    }
                }
            } else if listed, awaitsListing, let placeholder {
                awaitsListing = false
                setQuestion(latest(), missing: QuestionDocument.missingFiles(in: [], context: context), placeholder: placeholder)
            }
            if placeholder == nil, failed != nil || ContinuousClock.now >= deadline {
                awaitsListing = hasReference && !listed && failed == nil
                placeholder = showStandIn(for: context, missing: awaitsListing ? [] : QuestionDocument.missingFiles(in: [], context: context),
                                          activate: opening.byUser)
                if placeholder == nil { return }
            }
            if let placeholder {
                guard hasReference, windows.selectedEntry(for: path)?.id == placeholder else { return }
            }
            try? await Task.sleep(for: .milliseconds(placeholder == nil ? 50 : 250))
        }
    }

    private func showStandIn(for context: SidebarWorktreeContext, missing: [String], activate: Bool) -> UUID? {
        guard let entry = Self.placeholder(for: context, pane: inlinePane ?? PaneSlotID(), worktreePath: previewPath) else { return nil }
        setQuestion(context, missing: missing, placeholder: entry.id)
        show(entry, activate: activate)
        return entry.id
    }

    private func show(_ entry: FilePreviewHistory.Entry, activate: Bool) {
        windows.show(entry, activate: activate, inlinePane: inlinePane, resolveInlineWorktree: resolveInlineWorktree, catalogRequest: request)
    }

    /// Without a document, the agent's background is the thing to read. It is not a preview
    /// the agent made, so it stays out of the history.
    private static let standInName = "Question.md"

    private static func placeholder(for context: SidebarWorktreeContext, pane: PaneSlotID, worktreePath: String) -> FilePreviewHistory.Entry? {
        let text = context.questionCatchUp ?? context.question ?? ""
        guard let file = try? FilePreviewFile(.init(filename: standInName, bytes: Data(text.utf8))) else { return nil }
        return .init(preview: .init(files: [file]), pane: pane, worktreePath: worktreePath)
    }
}
