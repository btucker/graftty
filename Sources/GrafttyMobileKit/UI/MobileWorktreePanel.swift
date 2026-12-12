#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

struct MobileWorktreePanel<Content: View>: View {
    let host: Host
    let worktreePath: String
    let context: SidebarWorktreeContext?
    let models: AgentChatModelStore<String>
    let theme: GhosttyThemeColors
    var chat: Binding<Bool>? = nil
    let target: String?
    let ownedSession: String?
    let focusAgent: (String) -> Void
    let content: Content
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.biometricGate) private var gate
    @Environment(\.scenePhase) private var scenePhase
    @State private var panel = RemotePreviewHistory.Panel()
    @State private var pinned: RemotePreviewHistory.Entry?
    @State private var displayed: RemotePreviewHistory.Entry?
    @State private var error: String?
    private var ready: Bool { LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked) }
    private var key: String { ResourceOfferPolls.key(hostID: host.id, worktree: worktreePath) }
    private var ports: [RemoteOpenOffer] { coordinator?.previewHistory.ports(host: host.id, path: worktreePath) ?? [] }
    private var collections: [WorktreePreviewCollection] {
        RemoteOpenOffer.previewCollections(in: (coordinator?.resourceOfferPolls.snapshot(for: key)?.offers ?? []) + ports)
    }
    private var collection: WorktreePreviewCollection? {
        let items = collections
        let id = PreviewTimeline.selection(in: items.map(\.id), preferred: panel.collectionID)
        return items.first { $0.id == id }
    }
    private var participants: [ChatWorkspaceAgent] {
        let available = (context?.worktree.agents ?? []).filter { $0.chatAvailable == true || $0.finishedAt.map { Date().timeIntervalSince($0) <= 900 } == true }
        return available.map {
            ChatWorkspaceAgent(info: $0, model: models.model(for: $0.presentationSessionName ?? $0.id), connection: coordinator?.agentChatConnection(worktreePath: worktreePath, agentID: $0.id, on: host)
                               ?? .unavailable("The host connection is unavailable."))
        }
    }

    var body: some View {
        @Bindable var panel = panel
        WorktreePanelHost(selection: $panel.selection, chat: chat, context: context,
                          agents: panel.selection == nil ? [] : participants, target: target,
                          worktreePath: worktreePath, loadChanges: {
            guard ready, let coordinator, case .openResource(.changes(let files)) = try await coordinator.sendWorktreeManagement(
                .openResource(worktreeID: worktreePath, request: .changes), to: host, wake: .never) else { return [:] }
            return files
        }, focusAgent: focusAgent) {
            content
        } preview: { pins, focus in
            VStack {
                if collections.count > 1 {
                    Picker("Preview collection", selection: Binding(get: { collection?.id }, set: { panel.collectionID = $0 })) {
                        ForEach(collections) { Text($0.menuTitle).tag(Optional($0.id)) }
                    }
                }
                if let error { Text("Couldn’t load the latest preview. \(error)").font(.caption).padding(8) }
                if let displayed, let coordinator, ready, (displayed.offer.previewGroupID ?? displayed.offer.id) == collection?.id {
                    let versions = coordinator.previewHistory.revisions(of: displayed)
                    PreviewRevisionView(versions: versions, number: { $0.offer.contentRevision ?? 0 },
                                        captured: { $0.capturedAt }, document: { $0.files.first },
                                        pinned: Binding(get: {
                                            guard let pinned, pinned.scope == displayed.scope,
                                                  (pinned.offer.previewGroupID ?? pinned.offer.id) == collection?.id else { return nil }
                                            return pinned
                                        }, set: { pinned = $0 })) { version in
                        MobilePreviewCollection(urls: version.files, snapshot: version, theme: theme,
                            host: host, worktree: worktreePath, pins: pins, focusAgent: focus, embedded: true,
                            webView: { url, index in
                                let item = collection?.offers.indices.contains(index) == true ? collection?.offers[index] : nil
                                return AnyView(WorkspaceWebPreview(host: host, worktreePath: worktreePath,
                                    session: ownedSession == version.offer.paneSessionName ? ownedSession : nil,
                                    url: url, offerID: item?.id ?? version.offer.id, ready: ready, coordinator: coordinator))
                            }, dismiss: { panel.selection = nil })
                    }.id(collection?.id)
                } else if collections.isEmpty { ContentUnavailableView("No previews yet", systemImage: "doc.richtext") }
                else if error == nil { ProgressView() }
            }
            // A full-screen iPhone preview can suspend the presenting pane's
            // tasks. Keep its download and poll attached to the visible content.
            .task(id: "\(key)/\(collection?.id.uuidString ?? "")/\(collection?.contentRevision ?? 0)/\(ready)") {
                error = nil
                guard ready, let coordinator, let collection else { return }
                panel.collectionID = collection.id
                await load(collection, using: coordinator)
            }
            .task(id: "\(key)/\(ready)") {
                guard let coordinator, ready else { return }
                await coordinator.resourceOfferPolls.watch(key) {
                    try ResourceOfferPolls.offers(in: await coordinator.sendWorktreeManagement(.openResource(worktreeID: worktreePath,
                        request: .list), to: host, wake: .never))
                }
            }
        }
        .onChange(of: gate.isUnlocked) { _, unlocked in
            if !unlocked { panel.selection = nil }
        }
        .onAppear { coordinator?.previewHistory.register(panel, host: host.id, path: worktreePath) }
        .onDisappear { coordinator?.previewHistory.unregister(panel, host: host.id, path: worktreePath) }
    }

    private func load(_ collection: WorktreePreviewCollection, using coordinator: RemoteConnectionCoordinator) async {
        guard let offer = collection.offers.first else { return }
        let owner = offer.previewOwnerDeviceID == coordinator.localDeviceID ? offer.previewOwnerDeviceID : nil
        let scope = TerminalBrowserRequest.Scope(hostID: host.id, worktree: worktreePath,
                                                  sessionName: offer.paneSessionName ?? "", ownerDeviceID: owner)
        if let cached = coordinator.previewHistory.revisions(in: scope, group: collection.id).last, cached.offer == offer {
            displayed = cached
            return
        }
        while !Task.isCancelled {
            do {
                let files = try await FilePreviewDownload.download(collection.offers) { item, offset in
                    let response = try await coordinator.sendWorktreeManagement(.openResource(worktreeID: worktreePath,
                        request: .read(id: item.id, offset: offset)), to: host, wake: .never)
                    guard case .openResource(.chunk(let data)) = response else { throw FilePreviewDownload.Failure.invalidChunk }
                    return data
                }
                guard !Task.isCancelled else { files.forEach(FilePreviewDownload.remove); return }
                if ownedSession == offer.paneSessionName, offer.previewOwnerDeviceID == coordinator.localDeviceID {
                    for item in collection.offers { coordinator.completePreviewAutoOpen(item.id) }
                }
                displayed = coordinator.previewHistory.record(offer: offer, scope: scope, files: files,
                    byteCount: collection.offers.reduce(0) { $0 + $1.byteCount })
                error = nil
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}

/// The browser choice belongs to this page, so swiping to a different URL
/// cannot carry over a request to open Chrome.
private struct WorkspaceWebPreview: View {
    let host: Host
    let worktreePath: String
    let session: String?
    let url: URL
    let offerID: UUID
    let ready: Bool
    let coordinator: RemoteConnectionCoordinator
    @State private var useChrome = false
    @State private var authorizedChromeURL: URL?
    @State private var error: String?

    var body: some View {
        VStack {
            if let session {
                Toggle("Use host Chrome", isOn: $useChrome).font(.caption)
                    .onChange(of: useChrome) { _, enabled in if !enabled { authorizedChromeURL = nil } }
                if useChrome, authorizedChromeURL == url {
                    ChromeTabViewer(target: session, connectionProvider: { await coordinator.connection(for: host) },
                                    initialLaunch: ChromeTabInitialLaunch(id: offerID, url: url.absoluteString),
                                    paneReady: ready).id(url)
                } else if useChrome {
                    Group {
                        if let error { Text(error) } else { ProgressView("Opening host Chrome…") }
                    }.task(id: url) {
                        error = nil
                        authorizedChromeURL = nil
                        do {
                            try await WorktreePortClient.authorizePreview(url, in: worktreePath) { request in
                                try await coordinator.sendWorktreeManagement(request, to: host, wake: .never)
                            }
                            try Task.checkCancellation()
                            authorizedChromeURL = url
                        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                    }
                } else { HostBrowserView(url: url, host: host, coordinator: coordinator, previewWorktree: worktreePath).id(url) }
            } else {
                HostBrowserView(url: url, host: host, coordinator: coordinator, previewWorktree: worktreePath)
            }
        }
    }
}
#endif
