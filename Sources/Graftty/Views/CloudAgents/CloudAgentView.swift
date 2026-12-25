import AppKit
import GrafttyCommandUI
import GrafttyKit
import SwiftUI

/// The cloud agent a window shows, by its sidebar row. A window shows either
/// this or a local or paired worktree.
struct CloudAgentSelection: Equatable {
    private(set) var rowID: String?

    mutating func select(_ rowID: String, clearingOthers: () -> Void) {
        clearingOthers()
        self.rowID = rowID
    }

    mutating func clear() { rowID = nil }

    /// The row is gone once its agent is hidden or its connection is removed.
    mutating func reconcile(rowIDs: Set<String>) {
        if let rowID, !rowIDs.contains(rowID) { clear() }
    }
}

/// A cloud agent's chat, in the place of a worktree's terminals.
struct CloudAgentView: View {
    let rowID: String
    let theme: GhosttyTheme
    @ObservedObject private var agents = CloudAgentStore.shared
    @ObservedObject private var library = CloudLibrary.shared
    @State private var model = AgentChatModel(allowsSteering: true)
    @State private var problem: String?
    @State private var files: CloudSessionFiles?

    private var config: CloudConnection? {
        agents.connectionID(forRow: rowID).flatMap { id in library.connections.first { $0.id == id } }
    }

    var body: some View {
        if let agent = agents.details(forRow: rowID) {
            VStack(spacing: 0) {
                HStack {
                    if let problem { Text(problem).foregroundStyle(.red).lineLimit(2).textSelection(.enabled) }
                    Spacer()
                    if let config, let session = agent.sessionID { sessionMenu(config, session: session) }
                }.padding(.horizontal, 10).padding(.vertical, 6)
                AgentChatView(model: model, tabID: rowID, agentName: agent.name, connection: library.chat(rowID: rowID, agents: agents),
                              theme: theme.core, showTerminal: nil)
                    .cloudChatPreviews(model: model, problem: $problem)
            }
            .sheet(item: $files) { CloudSessionFilesSheet(files: $0) { problem = $0 } }
        }
    }

    /// Both actions apply to the newest run.
    private func sessionMenu(_ config: CloudConnection, session: String) -> some View {
        Menu("Session") {
            Button("Session Files…") {
                attempt { files = try await CloudSessionFiles.load(config: config, session: session) }
            }
            Button("Interrupt") { attempt { try await CloudClient(config).interrupt(session) } }
            Divider()
            Button("Copy Session ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session, forType: .string)
            }
        }.fixedSize()
    }

    private func attempt(_ action: @escaping @MainActor () async throws -> Void) {
        problem = nil
        Task { do { try await action() } catch { problem = error.localizedDescription } }
    }
}
