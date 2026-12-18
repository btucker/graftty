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

    private var sessions: [CloudSessionInfo] {
        feed?.state.presentedRows(of: host.id).first { $0.path == worktree }?.cloudSessions ?? []
    }

    @ViewBuilder private var choices: some View {
        if let menuContent { menuContent }
        if !sessions.isEmpty {
            Section("Cloud chats") {
                ForEach(sessions) { item in
                    Button { selectedCloud = item } label: {
                        Label("\(item.name) · \(item.connection)", systemImage: "cloud")
                    }
                }
            }
        }
    }

    var body: some View {
        NewAgentMenu(menuContent: sessions.isEmpty ? menuContent : AnyView(choices), label: label) { provider, operationID in
            guard let coordinator else { throw AgentLaunchError("The host connection is unavailable.") }
            let response = try await coordinator.sendWorktreeManagement(.addAgent(worktreeID: worktree,
                provider: provider, operationID: operationID), to: host)
            try Task.checkCancellation()
            switch response {
            case .created(_, let session): onSelect(session)
            case .error(_, let message, _, _): throw AgentLaunchError(message)
            default: throw AgentLaunchError("The host returned an unexpected response.")
            }
        }
        .sheet(item: $selectedCloud) { item in
            MobileCloudChat(host: host, path: worktree, item: item)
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
                .navigationTitle(item.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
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
