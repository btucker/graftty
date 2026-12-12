import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI

struct MacWorktreePanel<Content: View>: View {
    @State private var selection: WorktreePanel?
    @State private var pinned: ImagePreviewStore.Preview?
    let context: SidebarWorktreeContext?
    let worktreeKey: String
    let worktreePath: String
    let agents: () -> [ChatWorkspaceAgent]
    let chat: Binding<Bool>?
    let target: String?
    let theme: GhosttyTheme
    let focusAgent: (String) -> Void
    var remoteRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)?
    let content: Content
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
    private var navigation: FilePreviewNavigation {
        FilePreviewNavigation(worktreePath: worktreeKey, entries: entries, catalog: collections, isDocked: true,
                              onSelectEntry: { choice = $0.id }, onOpenCollection: { choice = $0.id })
    }
    private var choices: [FilePreviewNavigation.Choice] { navigation.choices }
    private var selectedID: UUID? { PreviewTimeline.selection(in: choices.map(\.id), preferred: choice) }
    private var collection: WorktreePreviewCollection? {
        guard let id = selectedID else { return nil }
        return collections.first { $0.id == id }
    }
    private var entry: FilePreviewHistory.Entry? {
        guard let id = selectedID else { return nil }
        return entries.first { $0.id == id }
    }

    var body: some View {
        WorktreePanelHost(selection: $selection, chat: chat, context: context, agents: selection == nil ? [] : agents(), target: target,
                          worktreePath: worktreePath, loadChanges: {
            guard case .changes(let files) = try await request(.changes) else { return [:] }
            return files
        }, focusAgent: focusAgent) {
            content
        } preview: { pins, focus in
            VStack {
                if entry == nil, choices.count > 1 {
                    Picker("Preview collection", selection: Binding(get: { selectedID }, set: { choice = $0 })) {
                        ForEach(choices) { Text($0.title).tag(Optional($0.id)) }
                    }.pickerStyle(.menu)
                }
                if let error {
                    Text("Couldn’t load the latest preview. \(error)").font(.caption).padding(8)
                }
                if let entry {
                    MacPreviewTimeline(entry: entry, pinned: $pinned) { preview in
                        FilePreviewTray(preview: preview, onDismiss: { selection = nil }, onInteraction: { _ in },
                                        isWindowed: true, theme: theme, navigation: navigation, pins: pins, focusAgent: focus)
                    }
                } else if choices.isEmpty {
                    ContentUnavailableView("No previews yet", systemImage: "doc.richtext")
                } else if error == nil { ProgressView() }
            }
        }
        .onChange(of: selection == .preview ? selectedID : nil, initial: true) { _, id in
            if let id { choice = id }
        }
        .task(id: selection == .preview ? collection.map { "\($0.id)/\($0.contentRevision)" } : nil) {
            error = nil
            guard selection == .preview, let collection else { return }
            while !Task.isCancelled, (entry?.preview.contentRevision ?? -1) < collection.contentRevision {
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
                    error = nil
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
        .onAppear { windows.registerWorkspace(subscriber, for: worktreeKey) }
        .onDisappear { windows.unregisterWorkspace(subscriber, for: worktreeKey) }
        .onChange(of: windows.workspaceSelections[worktreeKey]) { _, id in choice = id }
        .onChange(of: windows.revealPreview[worktreeKey], initial: true) { _, token in
            guard token != nil else { return }
            choice = windows.workspaceSelections[worktreeKey]
            selection = .preview
        }
        .task(id: selection == .preview) {
            guard selection == .preview else { return }
            await windows.offerPolls.watch(worktreeKey) { try ResourceOfferPolls.offers(in: await request(.list)) }
        }
    }

    @MainActor private func request(_ request: RemoteOpenRequest) async throws -> RemoteOpenResponse {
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

struct MacPreviewTimeline<Content: View>: View {
    let entry: FilePreviewHistory.Entry
    @Binding var pinned: ImagePreviewStore.Preview?
    @ViewBuilder let content: (ImagePreviewStore.Preview) -> Content

    var body: some View {
        let versions = entry.priorRevisions + [entry.preview]
        PreviewRevisionView(versions: versions, number: { $0.contentRevision }, captured: { $0.capturedAt },
                            document: { $0.files.first?.url },
                            pinned: Binding(get: { pinned?.id == entry.id ? pinned : nil }, set: { pinned = $0 }),
                            content: content).id(entry.id)
    }
}
