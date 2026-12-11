import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI

struct MacAgentChatWorkspace: View {
    let worktreeKey: String
    let worktreePath: String
    let agents: [ChatWorkspaceAgent]
    let initial: String
    let model: AgentChatModel
    let theme: GhosttyTheme
    let focused: Bool
    let showTerminal: (String) -> Void
    var remoteRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)?
    @Environment(\.pairedPreviewBrowser) private var pairedBrowser
    @ObservedObject private var history = FilePreviewHistory.shared
    @ObservedObject private var windows = FilePreviewWindows.shared
    @State private var subscriber = UUID()
    @State private var choice: UUID?
    @State private var error: String?

    private var entries: [FilePreviewHistory.Entry] { history.entries(for: worktreeKey) }
    private var collections: [WorktreePreviewCollection] {
        RemoteOpenOffer.previewCollections(in: windows.offerPolls.snapshot(for: worktreeKey)?.offers ?? [])
    }
    private var choices: [FilePreviewNavigation.Choice] {
        FilePreviewNavigation(worktreePath: worktreeKey, entries: entries, catalog: collections).choices
    }
    private var selected: FilePreviewNavigation.Choice? { choices.first { $0.id == choice } ?? choices.first }
    private var collection: WorktreePreviewCollection? { collections.first { $0.id == selected?.id } }
    private var entry: FilePreviewHistory.Entry? { entries.first { $0.id == selected?.id } }

    var body: some View {
        AgentChatWorkspace(agents: agents, initial: initial, model: model, theme: theme.core, isPaneFocused: focused,
                           hasPreview: !choices.isEmpty, previewTitle: selected?.title ?? "Preview", revealPreview: windows.revealPreview[worktreeKey], worktreePath: worktreePath, loadChanges: {
                               guard case .changes(let files) = try await request(.changes) else { return [:] }
                               return files
                           }, showTerminal: showTerminal) { pins, focus in
            VStack {
                if choices.count > 1 {
                    Picker("Preview collection", selection: Binding(get: { selected?.id }, set: { choice = $0 })) {
                        ForEach(choices) { Text($0.title).tag(Optional($0.id)) }
                    }.pickerStyle(.menu)
                }
                if let entry { MacChatPreview(entry: entry, theme: theme, pins: pins, focus: focus).id(entry.id) }
                else if let error { Text(error) } else { ProgressView() }
            }
            .task(id: collection.map { "\($0.id)/\($0.contentRevision)" }) {
                guard let collection, entry == nil || entry!.preview.contentRevision < collection.contentRevision else { return }
                error = nil
                do {
                    let files = try await FilePreviewCollectionLoader.load(collection, pairedBrowser: pairedBrowser, remote: remoteRequest != nil, request: request)
                    try Task.checkCancellation()
                    if let entry, entry.id == collection.id {
                        if entry.preview.contentRevision < collection.contentRevision {
                            windows.applyRevision(previewID: entry.id, worktreePath: worktreeKey, files: files, contentRevision: collection.contentRevision)
                        }
                    } else {
                        history.record(files: files, pane: PaneSlotID(), worktreePath: worktreeKey, id: collection.id,
                                       createdAt: collection.createdAt, contentRevision: collection.contentRevision)
                    }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
        .onAppear { windows.registerChat(subscriber, for: worktreeKey) }
        .onDisappear { windows.unregisterChat(subscriber, for: worktreeKey) }
        .onChange(of: windows.chatSelections[worktreeKey]) { _, id in choice = id }
        .task(id: worktreeKey) {
            await windows.offerPolls.watch(worktreeKey) { try ResourceOfferPolls.offers(in: await request(.list)) }
        }
    }

    private func request(_ request: RemoteOpenRequest) async throws -> RemoteOpenResponse {
        if let remoteRequest { return try await remoteRequest(request) }
        guard !worktreeKey.hasPrefix("remote-preview:") else { throw RemoteOpenStore.Failure.invalidFile }
        switch request {
        case .changes: return .changes(try await WorktreeChatChanges.read(in: worktreePath))
        case .list: return .offers(await RemoteOpenStore.shared.list(worktree: worktreeKey))
        case let .read(id, offset): return .chunk(try await RemoteOpenStore.shared.read(id: id, worktree: worktreeKey, offset: offset))
        default: throw RemoteOpenStore.Failure.invalidFile
        }
    }
}

private struct MacChatPreview: View {
    let entry: FilePreviewHistory.Entry
    let theme: GhosttyTheme
    let pins: [ChatPreviewPin]
    let focus: (String) -> Void
    @State private var browsing = false
    @State private var selected = 0
    var body: some View {
        let revisions = entry.priorRevisions + [entry.preview]
        VStack {
            if revisions.count > 1 {
                Button(browsing ? "Return to live preview" : "Revision history") {
                    selected = revisions.count - 1
                    browsing.toggle()
                }.buttonStyle(.borderless)
            }
            if browsing {
                TimeMachineStack(titles: revisions.map { "Revision \($0.contentRevision + 1)" }, selection: $selected) { i in tray(revisions[i]) }
            } else { tray(entry.preview) }
        }
    }

    private func tray(_ preview: ImagePreviewStore.Preview) -> some View {
        FilePreviewTray(preview: preview, onDismiss: {}, onInteraction: { _ in }, isWindowed: true, theme: theme,
                       pins: pins, focusAgent: focus)
    }
}
