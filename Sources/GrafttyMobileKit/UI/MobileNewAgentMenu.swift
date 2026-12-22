#if canImport(UIKit)
import SwiftUI
import GrafttyCommandUI
import GrafttyProtocol

struct MobileNewAgentMenu: View {
    let host: Host
    let worktree: String
    let onSelect: (String) -> Void
    var menuContent: AnyView? = nil
    var label: AnyView? = nil
    @Environment(\.remoteConnectionCoordinator) private var coordinator

    @Environment(\.multiHostFeed) private var feed
    @State private var selectedCloud: CloudSessionInfo?

    private var row: WorktreePanes? {
        feed?.state.presentedRows(of: host.id).first { $0.path == worktree }
    }
    private var sessions: [CloudSessionInfo] { row?.cloudSessions ?? [] }

    @ViewBuilder private var choices: some View {
        if let menuContent { menuContent }
        if !sessions.isEmpty {
            Section("Cloud chats") {
                ForEach(sessions) { item in
                    Button { selectedCloud = item } label: {
                        let count = item.teamInboxCount ?? 0
                        let badge = count > 0 ? " · Inbox (\(count))" : ""
                        Label("\(item.name) · \(item.connection)\(badge)", systemImage: "cloud")
                    }
                }
            }
        }
    }

    var body: some View {
        NewAgentMenu(menuContent: sessions.isEmpty ? menuContent : AnyView(choices), label: label,
                     installed: row?.installedAgents,
                     loadModels: AgentModelPicker.remote(target: worktree) { request in
                         guard let coordinator else { throw AgentLaunchError("The host connection is unavailable.") }
                         return try await coordinator.sendWorktreeManagement(request, to: host)
                     }) { provider, model, operationID in
            guard let coordinator else { throw AgentLaunchError("The host connection is unavailable.") }
            let response = try await coordinator.sendWorktreeManagement(.addAgent(worktreeID: worktree,
                provider: provider, model: model, operationID: operationID), to: host)
            try Task.checkCancellation()
            switch response {
            case .created(_, let session): onSelect(session)
            case .error(_, let message, _, _): throw AgentLaunchError(message)
            default: throw AgentLaunchError("The host returned an unexpected response.")
            }
        }
        .sheet(item: $selectedCloud) { item in
            MobileCloudChat(host: host, path: worktree, item: sessions.first { $0.id == item.id } ?? item)
        }
    }
}

private struct MobileCloudChat: View {
    let host: Host
    let path: String
    let item: CloudSessionInfo
    @Environment(\.dismiss) private var dismiss
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @State private var model: AgentChatModel
    @State private var preview: DownloadedPreview?
    @State private var requestedItem: String?
    @State private var previewError: String?

    init(host: Host, path: String, item: CloudSessionInfo) {
        self.host = host
        self.path = path
        self.item = item
        _model = State(initialValue: AgentChatModel(allowsSteering: item.allowsSteering ?? true))
    }

    var body: some View {
        NavigationStack {
            AgentChatView(model: model, tabID: item.id, agentName: item.name,
                connection: coordinator?.agentChatConnection(worktreePath: path, agentID: item.id, on: host)
                    ?? .unavailable("Reconnect the paired Mac to continue."),
                theme: .fallback, showTerminal: nil)
                .environment(\.openChatPreview, { requestedItem = $0 })
                .overlay { if requestedItem != nil { ProgressView("Loading preview…").padding().background(.regularMaterial) } }
                .task(id: requestedItem) {
                    guard let id = requestedItem else { return }
                    defer { if requestedItem == id { requestedItem = nil } }
                    do {
                        let offers = try await model.preparePreview(itemID: id)
                        let files = try await FilePreviewDownload.download(offers) { offer, offset in
                            try await model.readPreview(id: offer.id, offset: offset)
                        }
                        let downloaded = DownloadedPreview(files: files, offer: offers[0])
                        try Task.checkCancellation()
                        guard files.allSatisfy(MobilePreviewCollection.canPreview) else {
                            throw FilePreviewDownload.Failure.invalidOffer
                        }
                        preview = downloaded
                    } catch {
                        if !Task.isCancelled { previewError = error.localizedDescription }
                    }
                }
                .sheet(item: $preview) { file in
                    MobilePreviewCollection(urls: file.files, snapshot: file, theme: .fallback, dismiss: { preview = nil })
                }
                .alert("Could not open preview", isPresented: Binding(get: { previewError != nil },
                    set: { if !$0 { previewError = nil } })) { Button("OK") {} }
                    message: { Text(previewError ?? "") }
                .navigationTitle(item.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if let count = item.teamInboxCount {
                        ToolbarItem(placement: .topBarLeading) {
                            CloudTeamInboxButton(model: model, count: count)
                        }
                    }
                    if let lines = item.memory {
                        ToolbarItem(placement: .topBarLeading) {
                            Menu {
                                Section("Memory at launch") {
                                    ForEach(lines.indices, id: \.self) { Text(lines[$0]) }
                                }
                            } label: { Label("Session memory", systemImage: "info.circle") }
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}
#endif
