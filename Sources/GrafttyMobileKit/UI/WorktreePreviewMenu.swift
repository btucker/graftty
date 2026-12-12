#if canImport(UIKit)
import SwiftUI
import GrafttyCommandUI
import GrafttyProtocol

/// Manual worktree library. Browsing a snapshot never takes terminal ownership.
struct WorktreePreviewMenu: View {
    let host: Host
    let worktree: String
    let theme: GhosttyThemeColors
    var usesFloatingStyle = false
    var openLatest: (() -> Void)? = nil
    var latestFilename: String? = nil
    var isLatestBusy = false
    /// Lists through the enclosing browser button's transport, which the
    /// shared poll may use in its place.
    var managementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.biometricGate) private var gate
    @State private var offers: [RemoteOpenOffer] = []
    @State private var presented: DownloadedPreview?
    @State private var loading = false
    @State private var download: Task<Void, Never>?
    @State private var downloadID: UUID?
    @State private var error: String?
    @State private var refresh: Task<Void, Never>?

    private var collections: [WorktreePreviewCollection] { RemoteOpenOffer.previewCollections(in: offers + (coordinator?.previewHistory.ports(host: host.id, path: worktree) ?? [])) }
    private var ready: Bool { LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked) }
    private var scope: String { "\(host.id):\(worktree):\(ready)" }
    private var pollKey: String { ResourceOfferPolls.key(hostID: host.id, worktree: worktree) }

    var body: some View {
        Group {
            if let openLatest {
                TerminalFloatingGlyphButton(systemName: "doc.richtext", accessibilityLabel: "Preview",
                    isBusy: isLatestBusy || loading, action: openLatest)
                    .accessibilityValue(latestFilename ?? "")
                    .accessibilityHint("Preview the latest files; hold to browse worktree previews")
                    .contextMenu { library }
                    .overlay(alignment: .topTrailing) {
                        Circle().fill(.tint).frame(width: 8, height: 8)
                            .accessibilityHidden(true).allowsHitTesting(false)
                    }
            } else if usesFloatingStyle { libraryMenu.buttonStyle(.plain) }
            else { libraryMenu }
        }
        .disabled(loading || isLatestBusy || !ready)
        .overlay { if loading && !usesFloatingStyle { ProgressView().controlSize(.mini) } }
        .task(id: scope) {
            offers = []
            guard ready, let coordinator else { return }
            // Each pane's browser button on this worktree shares this poll.
            await coordinator.resourceOfferPolls.watch(pollKey) { [host, worktree, managementTransport] in
                let request = WorktreeManagementRequest.openResource(worktreeID: worktree, request: .list)
                if let managementTransport { return try ResourceOfferPolls.offers(in: await managementTransport(request, host)) }
                return try ResourceOfferPolls.offers(in: await coordinator.sendWorktreeManagement(request, to: host, wake: .never))
            }
        }
        .onChange(of: coordinator?.resourceOfferPolls.snapshot(for: pollKey), initial: true) { _, snapshot in
            guard ready, let snapshot else { return }
            offers = snapshot.offers
            refreshPresented()
        }
        .sheet(item: $presented, onDismiss: { refresh?.cancel() }) { item in
            MobilePreviewCollection(urls: item.files, snapshot: item, theme: theme, host: host, worktree: worktree, dismiss: { presented = nil })
        }
        .onChange(of: scope) { _, _ in
            cancelDownload()
            if UIDevice.current.userInterfaceIdiom != .pad { presented = nil }
        }
        .onChange(of: pollKey) { _, _ in presented = nil }
        .onChange(of: gate.isUnlocked) { _, unlocked in
            if !unlocked { presented = nil }
        }
        .onDisappear { cancelDownload() }
        .alert("Could not open preview", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private var libraryMenu: some View {
        Menu { library } label: {
            if usesFloatingStyle {
                TerminalFloatingGlyph(systemName: "doc.richtext", isBusy: loading)
            } else {
                Label("Worktree previews", systemImage: "doc.richtext").labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .accessibilityLabel(usesFloatingStyle ? "Preview" : "Worktree previews")
        .accessibilityHint("Browse worktree previews")
    }

    private var library: some View {
        Group {
            if let panel = coordinator?.previewHistory.panel(host: host.id, path: worktree) {
                Button(panel.selection == .preview ? "Close Preview" : "Preview", systemImage: "sidebar.right") {
                    panel.selection = panel.selection == .preview ? nil : .preview
                }
                Button("Evolution", systemImage: "clock.arrow.circlepath") { panel.selection = .evolution }
                Button("Changes", systemImage: "plus.forwardslash.minus") { panel.selection = .changes }
                Divider()
            }
            if collections.isEmpty { Text("No previews in this worktree") }
            ForEach(collections) { collection in
                Button(collection.menuTitle) {
                    if let panel = coordinator?.previewHistory.panel(host: host.id, path: worktree) {
                        panel.collectionID = collection.id
                        panel.selection = .preview
                    } else { open(collection.offers) }
                }
            }
        }
    }

    /// Keeps an open library preview current. Reusing its identity updates the sheet
    /// in place; a failed attempt leaves its content showing until the next poll.
    private func refreshPresented() {
        guard refresh == nil, let item = presented, let coordinator,
              let collection = RemoteImageOffers.revisedCollection(of: item.offer, in: offers),
              let offer = collection.first(where: { $0.id == item.offer.id }) else { return }
        refresh = Task { @MainActor in
            defer { refresh = nil }
            guard let files = try? await FilePreviewDownload.download(collection, read: { offer, offset in
                try await readChunk(offer, offset: offset, coordinator: coordinator)
            }) else { return }
            guard presented?.id == item.id else { files.forEach(FilePreviewDownload.remove); return }
            presented = DownloadedPreview(id: item.id, files: files, offer: offer)
        }
    }

    private func open(_ collection: [RemoteOpenOffer]) {
        guard !loading, ready, let coordinator else { return }
        loading = true
        let id = UUID()
        downloadID = id
        download = Task { @MainActor in
            defer { if downloadID == id { loading = false; download = nil; downloadID = nil } }
            do {
                let files = try await FilePreviewDownload.download(collection) { offer, offset in
                    try await readChunk(offer, offset: offset, coordinator: coordinator)
                }
                guard ready, !Task.isCancelled else { files.forEach(FilePreviewDownload.remove); return }
                presented = DownloadedPreview(files: files, offer: collection[0])
            } catch is CancellationError {} catch { if downloadID == id { self.error = error.localizedDescription } }
        }
    }

    private func readChunk(_ offer: RemoteOpenOffer, offset: Int, coordinator: RemoteConnectionCoordinator) async throws -> Data {
        let response = try await coordinator.sendWorktreeManagement(
            .openResource(worktreeID: worktree, request: .read(id: offer.id, offset: offset)), to: host)
        guard case .openResource(.chunk(let data)) = response else { throw FilePreviewDownload.Failure.invalidChunk }
        return data
    }

    private func cancelDownload() {
        download?.cancel(); download = nil; downloadID = nil; loading = false; error = nil
        refresh?.cancel()
    }
}

private final class DownloadedPreview: Identifiable, Sendable {
    let id: UUID
    let files: [URL]
    let offer: RemoteOpenOffer
    init(id: UUID = UUID(), files: [URL], offer: RemoteOpenOffer) {
        self.id = id
        self.files = files
        self.offer = offer
    }
    deinit { files.forEach(FilePreviewDownload.remove) }
}
#endif
