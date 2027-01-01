#if canImport(UIKit)
import SwiftUI
import GrafttyCommandUI
import GrafttyProtocol

/// Home and the terminal can both read the worktree library without attaching a pane.
@MainActor
struct MobilePreviewSource {
    let host: Host
    let worktree: String
    let coordinator: RemoteConnectionCoordinator
    let managementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)?

    var pollKey: String { ResourceOfferPolls.key(hostID: host.id, worktree: worktree) }

    func watch() async {
        await coordinator.resourceOfferPolls.watch(pollKey) {
            let request = WorktreeManagementRequest.openResource(worktreeID: worktree, request: .list)
            if let managementTransport { return try ResourceOfferPolls.offers(in: await managementTransport(request, host)) }
            return try ResourceOfferPolls.offers(in: await coordinator.sendWorktreeManagement(request, to: host, wake: .never))
        }
    }

    func download(_ collection: [RemoteOpenOffer]) async throws -> [URL] {
        try await FilePreviewDownload.download(collection) { offer, offset in
            try await coordinator.readPreviewChunk(offer, offset: offset, worktree: worktree, host: host,
                                                   managementTransport: managementTransport)
        }
    }
}

/// One worktree's previews: what the host offers, the one being downloaded and
/// the one on screen. It outlives the button, which can hide between offers.
@MainActor @Observable
final class WorktreePreviewLibrary {
    /// The offers with the poll they came from, so they never pass for another worktree's.
    private var listed: (pollKey: String, offers: [RemoteOpenOffer])?
    fileprivate(set) var isReady = false
    fileprivate(set) var loading = false
    fileprivate var presented: DownloadedPreview?
    fileprivate var error: String?
    @ObservationIgnored private var download: Task<Void, Never>?
    @ObservationIgnored private var downloadID: UUID?
    @ObservationIgnored fileprivate var refresh: Task<Void, Never>?

    func collections(for host: Host, worktree: String) -> [WorktreePreviewCollection] {
        guard let listed, listed.pollKey == ResourceOfferPolls.key(hostID: host.id, worktree: worktree) else { return [] }
        return RemoteOpenOffer.previewCollections(in: listed.offers)
    }

    fileprivate func list(_ offers: [RemoteOpenOffer], from source: MobilePreviewSource) {
        listed = (source.pollKey, offers)
        refreshPresented(from: source)
    }

    /// Keeps an open library preview current. Reusing its identity updates the sheet
    /// in place; a failed attempt leaves its content showing until the next poll.
    private func refreshPresented(from source: MobilePreviewSource) {
        guard refresh == nil, let item = presented, let offers = listed?.offers,
              let collection = RemoteImageOffers.revisedCollection(of: item.offer, in: offers),
              let offer = collection.first(where: { $0.id == item.offer.id }) else { return }
        refresh = Task { @MainActor in
            defer { refresh = nil }
            guard let files = try? await source.download(collection) else { return }
            guard presented?.id == item.id else { files.forEach(FilePreviewDownload.remove); return }
            presented = DownloadedPreview(id: item.id, files: files, offer: offer)
        }
    }

    fileprivate func open(_ collection: [RemoteOpenOffer], from source: MobilePreviewSource?) {
        guard !loading, isReady, let source else { return }
        loading = true
        let id = UUID()
        downloadID = id
        download = Task { @MainActor in
            defer { if downloadID == id { loading = false; download = nil; downloadID = nil } }
            do {
                let files = try await source.download(collection)
                guard isReady, !Task.isCancelled else { files.forEach(FilePreviewDownload.remove); return }
                presented = DownloadedPreview(files: files, offer: collection[0])
            } catch is CancellationError {} catch { if downloadID == id { self.error = error.localizedDescription } }
        }
    }

    fileprivate func cancelDownload() {
        download?.cancel(); download = nil; downloadID = nil; loading = false; error = nil
        refresh?.cancel()
    }
}

/// Polls the host for a worktree's previews and presents the chosen one. It
/// goes on a view that stays mounted while the library's button is hidden.
struct WorktreePreviewPresenter: ViewModifier {
    let library: WorktreePreviewLibrary
    let host: Host
    let worktree: String
    let theme: GhosttyThemeColors
    var managementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.biometricGate) private var gate

    private var ready: Bool { LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked) }
    private var scope: String { "\(host.id):\(worktree):\(ready)" }
    private var pollKey: String { ResourceOfferPolls.key(hostID: host.id, worktree: worktree) }
    private var source: MobilePreviewSource? {
        coordinator.map { MobilePreviewSource(host: host, worktree: worktree, coordinator: $0, managementTransport: managementTransport) }
    }

    func body(content: Content) -> some View {
        @Bindable var library = library
        content
        .task(id: scope) {
            guard ready else { return }
            await source?.watch()
        }
        .onChange(of: ready, initial: true) { _, ready in library.isReady = ready }
        .onChange(of: coordinator?.resourceOfferPolls.snapshot(for: pollKey), initial: true) { _, snapshot in
            guard ready, let snapshot, let source else { return }
            library.list(snapshot.offers, from: source)
        }
        .sheet(item: $library.presented, onDismiss: { library.refresh?.cancel() }) { item in
            MobilePreviewCollection(urls: item.files, snapshot: item, theme: theme, dismiss: { library.presented = nil })
                .mobileAgentLinks(host: host, worktreePath: worktree)
        }
        .onChange(of: scope) { _, _ in
            library.cancelDownload()
            if UIDevice.current.userInterfaceIdiom != .pad { library.presented = nil }
        }
        .onChange(of: pollKey) { _, _ in library.presented = nil }
        .onChange(of: gate.isUnlocked) { _, unlocked in
            if !unlocked { library.presented = nil }
        }
        .onDisappear { library.cancelDownload() }
        .alert("Could not open preview", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
    }
}

/// Manual worktree library. Browsing a snapshot never takes terminal ownership.
struct WorktreePreviewMenu: View {
    let host: Host
    let worktree: String
    let theme: GhosttyThemeColors
    var usesFloatingStyle = false
    var openLatest: (() -> Void)? = nil
    var latestFilename: String? = nil
    var isLatestBusy = false
    /// List and read through the same transport as the enclosing browser button.
    var managementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil
    @State private var library = WorktreePreviewLibrary()

    var body: some View {
        WorktreePreviewButton(library: library, host: host, worktree: worktree, usesFloatingStyle: usesFloatingStyle,
                              openLatest: openLatest, latestFilename: latestFilename, isLatestBusy: isLatestBusy,
                              managementTransport: managementTransport)
            .modifier(WorktreePreviewPresenter(library: library, host: host, worktree: worktree, theme: theme,
                                               managementTransport: managementTransport))
    }
}

/// Opens a library that a `WorktreePreviewPresenter` keeps current.
struct WorktreePreviewButton: View {
    let library: WorktreePreviewLibrary
    let host: Host
    let worktree: String
    var usesFloatingStyle = false
    /// Whether it sits in another menu, which shows its title.
    var isMenuItem = false
    var openLatest: (() -> Void)? = nil
    var latestFilename: String? = nil
    var isLatestBusy = false
    var managementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil
    @Environment(\.remoteConnectionCoordinator) private var coordinator

    private var collections: [WorktreePreviewCollection] { library.collections(for: host, worktree: worktree) }

    var body: some View {
        Group {
            if let openLatest {
                TerminalFloatingGlyphButton(systemName: "doc.richtext", accessibilityLabel: "Preview",
                    isBusy: isLatestBusy || library.loading, action: openLatest)
                    .accessibilityValue(latestFilename ?? "")
                    .accessibilityHint("Preview the latest files; hold to browse worktree previews")
                    .contextMenu { choices }
                    .overlay(alignment: .topTrailing) {
                        Circle().fill(.tint).frame(width: 8, height: 8)
                            .accessibilityHidden(true).allowsHitTesting(false)
                    }
            } else if usesFloatingStyle { menu.buttonStyle(.plain) }
            else { menu }
        }
        .disabled(library.loading || isLatestBusy || !library.isReady)
        .overlay { if library.loading && !usesFloatingStyle && !isMenuItem { ProgressView().controlSize(.mini) } }
    }

    private var menu: some View {
        Menu { choices } label: {
            if usesFloatingStyle {
                TerminalFloatingGlyph(systemName: "doc.richtext", isBusy: library.loading)
            } else if isMenuItem {
                Label("Worktree previews", systemImage: "doc.richtext")
            } else {
                Label("Worktree previews", systemImage: "doc.richtext").labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .accessibilityLabel(usesFloatingStyle ? "Preview" : "Worktree previews")
        .accessibilityHint("Browse worktree previews")
    }

    private var choices: some View {
        Group {
            if collections.isEmpty { Text("No previews in this worktree") }
            ForEach(collections) { collection in
                Button(collection.menuTitle) {
                    library.open(collection.offers, from: coordinator.map {
                        MobilePreviewSource(host: host, worktree: worktree, coordinator: $0, managementTransport: managementTransport)
                    })
                }
            }
        }
    }
}

extension RemoteConnectionCoordinator {
    func readPreviewChunk(_ offer: RemoteOpenOffer, offset: Int, worktree: String, host: Host,
        managementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil
    ) async throws -> Data {
        let request = WorktreeManagementRequest.openResource(worktreeID: worktree, request: .read(id: offer.id, offset: offset))
        let response: WorktreeManagementResponse
        if let managementTransport { response = try await managementTransport(request, host) }
        else { response = try await sendWorktreeManagement(request, to: host) }
        guard case .openResource(.chunk(let data)) = response else { throw FilePreviewDownload.Failure.invalidChunk }
        return data
    }
}

final class DownloadedPreview: Identifiable, Sendable {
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
