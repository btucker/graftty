#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

struct MobileAgentChatView: View {
    let host: Host
    let worktreePath: String
    let agent: AgentSessionInfo
    let models: AgentChatModelStore<String>
    let theme: GhosttyThemeColors
    var agents: [AgentSessionInfo] = []
    var isPaneFocused: Bool = true
    var ownedSession: String?
    let showTerminal: (String) -> Void
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.biometricGate) private var gate
    @Environment(\.scenePhase) private var scenePhase
    @State private var subscriber = UUID()
    @State private var selected: UUID?
    @State private var displayed: RemotePreviewHistory.Entry?
    @State private var error: String?
    @State private var browsing = false
    @State private var revision = 0
    @State private var fileIndex = 0
    @State private var useChrome = false
    @State private var authorizedChromeURL: URL?

    private var ready: Bool { LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked) }
    private var key: String { ResourceOfferPolls.key(hostID: host.id, worktree: worktreePath) }
    private var ports: [RemoteOpenOffer] { coordinator?.previewHistory.ports(host: host.id, path: worktreePath) ?? [] }
    private var collections: [WorktreePreviewCollection] {
        RemoteOpenOffer.previewCollections(in: (coordinator?.resourceOfferPolls.snapshot(for: key)?.offers ?? []) + ports)
    }
    private var collection: WorktreePreviewCollection? { collections.first { $0.id == selected } ?? collections.first }
    private var participants: [ChatWorkspaceAgent] {
        var available = agents.filter { $0.chatAvailable == true || $0.finishedAt.map { Date().timeIntervalSince($0) <= 900 } == true }
        if !available.contains(where: { $0.id == agent.id }) { available.append(agent) }
        return available.map {
            ChatWorkspaceAgent(info: $0, model: models.model(for: $0.presentationSessionName ?? $0.id), connection: coordinator?.agentChatConnection(worktreePath: worktreePath, agentID: $0.id, on: host)
                               ?? .unavailable("The host connection is unavailable."))
        }
    }

    var body: some View {
        AgentChatWorkspace(agents: participants, initial: agent.id, theme: theme, isPaneFocused: isPaneFocused,
                           hasPreview: !collections.isEmpty, previewTitle: collection?.title ?? "Preview", revealPreview: ports.last?.id, worktreePath: worktreePath, loadChanges: {
                               guard ready, let coordinator, case .openResource(.changes(let files)) = try await coordinator.sendWorktreeManagement(
                                .openResource(worktreeID: worktreePath, request: .changes), to: host, wake: .never) else { return [:] }
                               return files
                           }, showTerminal: showTerminal) { pins, focus in
            VStack {
                if collections.count > 1 {
                    Picker("Preview collection", selection: Binding(get: { collection?.id }, set: { selected = $0 })) {
                        ForEach(collections) { Text($0.menuTitle).tag(Optional($0.id)) }
                    }
                }
                if let displayed, let coordinator, ready, (displayed.offer.previewGroupID ?? displayed.offer.id) == collection?.id {
                    let versions = coordinator.previewHistory.revisions(of: displayed)
                    if versions.count > 1 {
                        Button(browsing ? "Return to live preview" : "Revision history") {
                            revision = versions.count - 1
                            browsing.toggle()
                        }
                    }
                    if browsing {
                        TimeMachineStack(titles: versions.map { "Revision \(($0.offer.contentRevision ?? 0) + 1)" }, selection: $revision) {
                            document(versions[$0], pins: pins, focus: focus)
                        }
                    } else { document(displayed, pins: pins, focus: focus) }
                } else if let error { Text(error) } else { ProgressView() }
            }
        }
        .task(id: "\(key)/\(collection?.id.uuidString ?? "")/\(collection?.contentRevision ?? 0)/\(ready)") {
            guard ready, let coordinator, let collection, let offer = collection.offers.first else { displayed = nil; return }
            let scope = TerminalBrowserRequest.Scope(hostID: host.id, worktree: worktreePath, sessionName: offer.paneSessionName ?? "", ownerDeviceID: nil)
            if let cached = coordinator.previewHistory.revisions(in: scope, group: collection.id).last, cached.offer == offer {
                displayed = cached
                return
            }
            error = nil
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
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .task(id: "\(key)/\(ready)") {
            guard let coordinator, ready else { return }
            await coordinator.resourceOfferPolls.watch(key) {
                try ResourceOfferPolls.offers(in: await coordinator.sendWorktreeManagement(.openResource(worktreeID: worktreePath,
                    request: .list), to: host, wake: .never))
            }
        }
        .onAppear { coordinator?.previewHistory.setChat(subscriber, open: true, host: host.id, path: worktreePath) }
        .onDisappear { coordinator?.previewHistory.setChat(subscriber, open: false, host: host.id, path: worktreePath) }
        .onChange(of: ports.last?.id) { _, id in if let id { selected = id } }
        .onChange(of: collection?.id) { _, _ in browsing = false; fileIndex = 0; useChrome = false }
    }

    @ViewBuilder private func document(_ entry: RemotePreviewHistory.Entry, pins: [ChatPreviewPin], focus: @escaping (String) -> Void) -> some View {
        if !entry.files.isEmpty {
            let index = min(fileIndex, entry.files.count - 1)
            let url = entry.files[index]
            if entry.files.count > 1 {
                Picker("Preview item", selection: $fileIndex) {
                    ForEach(entry.files.indices, id: \.self) { i in
                        let file = entry.files[i]
                        Text(file.isFileURL ? file.lastPathComponent : file.absoluteString).tag(i)
                    }
                }
            }
            if url.isFileURL {
                NativeFilePreview(url: url, collectionTheme: theme, pins: pins, focusAgent: focus).id(url)
            } else if let coordinator {
                if let session = ownedSession, entry.offer.paneSessionName == session {
                    Toggle("Use host Chrome", isOn: $useChrome).font(.caption)
                        .onChange(of: useChrome) { _, enabled in if !enabled { authorizedChromeURL = nil } }
                    if useChrome, authorizedChromeURL == url {
                        ChromeTabViewer(target: session, connectionProvider: { await coordinator.connection(for: host) },
                                        initialLaunch: ChromeTabInitialLaunch(id: collection?.offers.indices.contains(index) == true ? collection!.offers[index].id : entry.offer.id, url: url.absoluteString),
                                        paneReady: ready && isPaneFocused).id(url)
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
                } else { HostBrowserView(url: url, host: host, coordinator: coordinator, previewWorktree: worktreePath).id(url) }
            }
        }
    }
}
#endif
