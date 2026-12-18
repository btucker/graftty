import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

@MainActor
struct FilePreviewToolbarButton: View {
    let worktreePath: String
    let inlinePane: PaneSlotID?
    let resolveInlineWorktree: ((PaneSlotID) -> String?)?
    private let catalogRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)?
    @State private var catalog: [WorktreePreviewCollection] = []
    @State private var loading = false
    @State private var error: String?
    @State private var download: Task<Void, Never>?
    @State private var downloadID: UUID?
    @ObservedObject private var history: FilePreviewHistory
    @ObservedObject private var windows: FilePreviewWindows
    @ObservedObject private var inline: ImagePreviewStore

    init(worktreePath: String, inlinePane: PaneSlotID?, resolveInlineWorktree: ((PaneSlotID) -> String?)? = nil,
         catalogRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)? = nil) {
        self.init(worktreePath: worktreePath, inlinePane: inlinePane, resolveInlineWorktree: resolveInlineWorktree,
                  history: .shared, windows: .shared, inline: .shared, catalogRequest: catalogRequest)
    }

    init(worktreePath: String, inlinePane: PaneSlotID?, resolveInlineWorktree: ((PaneSlotID) -> String?)? = nil,
         history: FilePreviewHistory, windows: FilePreviewWindows, inline: ImagePreviewStore,
         catalogRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)? = nil) {
        self.catalogRequest = catalogRequest
        self.worktreePath = worktreePath
        self.inlinePane = inlinePane
        self.resolveInlineWorktree = resolveInlineWorktree
        self.history = history
        self.windows = windows
        self.inline = inline
    }

    var entries: [FilePreviewHistory.Entry] {
        let panePreviews: [PaneSlotID: ImagePreviewStore.Preview]
        if let resolveInlineWorktree {
            panePreviews = inline.previews.filter { resolveInlineWorktree($0.key) == worktreePath }
        } else {
            panePreviews = inline.previews(forWorktreePath: worktreePath)
        }
        var active = panePreviews.map { pane, preview in
            FilePreviewHistory.Entry(preview: preview, pane: pane, worktreePath: worktreePath)
        }
        if let open = windows.selectedEntry(for: worktreePath) {
            active.append(open)
        }
        if let hidden = windows.hiddenEntry(for: worktreePath) { active.append(hidden) }
        return history.entries(for: worktreePath, including: active)
    }

    private var activeInline: (key: PaneSlotID, value: ImagePreviewStore.Preview)? {
        guard let pane = inlinePane, let preview = inline.previews[pane] else { return nil }
        if let resolveInlineWorktree {
            guard resolveInlineWorktree(pane) == worktreePath else { return nil }
        } else if inline.previews(forWorktreePath: worktreePath)[pane] == nil { return nil }
        return (pane, preview)
    }
    var isPreviewOpen: Bool { activeInline != nil || windows.selectedEntry(for: worktreePath) != nil }
    var displayTitle: String {
        windows.selectedEntry(for: worktreePath)?.title ?? activeInline?.value.filename
            ?? windows.hiddenEntry(for: worktreePath)?.title ?? entries.first?.title ?? catalog.first?.title ?? "Preview"
    }
    func togglePreview() {
        if let entry = windows.selectedEntry(for: worktreePath) {
            if windows.isInFront(worktreePath, event: NSApp.currentEvent) {
                windows.hide(entry, inlinePane: nil)
            } else {
                windows.raise(worktreePath: worktreePath)
            }
        } else if let activeInline {
            windows.hide(.init(preview: activeInline.value, pane: activeInline.key, worktreePath: worktreePath), inlinePane: activeInline.key)
        } else if windows.restoreHidden(for: worktreePath, inlinePane: inlinePane, resolveWorktree: resolveInlineWorktree) {
            return
        } else if let latest = entries.first { show(latest) }
        else if let latest = catalog.first { openCollection(latest) }
    }

    var body: some View {
        Group {
        if !entries.isEmpty || !catalog.isEmpty {
            Menu {
                ForEach(FilePreviewNavigation(worktreePath: worktreePath, entries: entries, catalog: catalog).choices) { choice in
                    Button(choice.title) {
                        switch choice {
                        case .session(let entry): show(entry)
                        case .stored(let collection): openCollection(collection)
                        }
                    }
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label(displayTitle, systemImage: "doc.richtext").lineLimit(1).frame(maxWidth: 140)
                    Image(systemName: "doc.richtext")
                }.padding(.horizontal, 7).frame(height: 28)
                    .background(isPreviewOpen ? Color.primary.opacity(0.12) : .clear, in: Capsule())
            } primaryAction: {
                togglePreview()
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: true)
            .help("\(displayTitle). Click to bring the preview forward or hide it if already in front. Use the menu for recent previews.")
            .accessibilityLabel("Preview")
            .accessibilityValue("Worktree preview history")
            .disabled(loading)
        } else {
            // Keep the catalog task mounted before this client has any history.
            Color.clear.frame(width: 0, height: 0)
        }
        }
        .task(id: worktreePath) {
            catalog = []
            // The preview window for this worktree shares this poll.
            await windows.offerPolls.watch(worktreePath) { try ResourceOfferPolls.offers(in: await request(.list)) }
        }
        .onChange(of: windows.offerPolls.snapshot(for: worktreePath), initial: true) { _, snapshot in
            guard let snapshot else { return }
            catalog = RemoteOpenOffer.previewCollections(in: snapshot.offers)
            windows.syncCatalog(catalog, worktreePath: worktreePath) { try await self.request($0) }
        }
        .onChange(of: worktreePath) { _, _ in cancelDownload() }
        .onDisappear { cancelDownload() }
        .alert("Could not open preview", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func request(_ request: RemoteOpenRequest) async throws -> RemoteOpenResponse {
        if let catalogRequest { return try await catalogRequest(request) }
        switch request {
        case .list: return .offers(await RemoteOpenStore.shared.list(worktree: worktreePath))
        case let .read(id, offset): return .chunk(try await RemoteOpenStore.shared.read(id: id, worktree: worktreePath, offset: offset))
        default: throw RemoteOpenStore.Failure.invalidFile
        }
    }

    private func openCollection(_ collection: WorktreePreviewCollection) {
        guard !loading else { return }
        loading = true
        let id = UUID()
        downloadID = id
        download = Task { @MainActor in
            defer { if downloadID == id { loading = false; download = nil; downloadID = nil } }
            do {
                let files = try await FilePreviewCollectionLoader.load(collection) { try await request($0) }
                try Task.checkCancellation()
                let entry = history.record(files: files, pane: inlinePane ?? PaneSlotID(), worktreePath: worktreePath,
                    id: collection.id, createdAt: collection.createdAt, contentRevision: collection.contentRevision)
                show(entry)
            } catch is CancellationError {} catch { if downloadID == id { self.error = error.localizedDescription } }
        }
    }

    private func cancelDownload() {
        download?.cancel(); download = nil; downloadID = nil; loading = false; error = nil
    }

    private func show(_ entry: FilePreviewHistory.Entry) {
        windows.show(entry, inlinePane: inlinePane, resolveInlineWorktree: resolveInlineWorktree, catalogRequest: catalogRequest)
    }
}
