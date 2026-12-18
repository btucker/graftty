import SwiftUI
import GrafttyProtocol

/// Both clients review the host's current queue. Opening this sheet never
/// submits a prompt or clears a note.
public struct CloudTeamInboxButton: View {
    let model: AgentChatModel
    let count: Int
    @State private var showing = false

    public init(model: AgentChatModel, count: Int) {
        self.model = model
        self.count = count
    }

    public var body: some View {
        Button { showing = true } label: {
            Label(count == 0 ? "Team Inbox" : "Team Inbox (\(count))", systemImage: count == 0 ? "tray" : "tray.full")
        }
        .sheet(isPresented: $showing) { CloudTeamInboxView(model: model) }
    }
}

private struct CloudTeamInboxView: View {
    let model: AgentChatModel
    @Environment(\.dismiss) private var dismiss
    @State private var notes: [CloudTeamNote] = []
    @State private var sending: CloudTeamNote?
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Team Inbox").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button { Task { await perform(.list) } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            if notes.isEmpty && !busy && problem == nil {
                Text("No pending team messages.").foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(notes) { note in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(note.sender).font(.headline)
                                if note.urgent { Text("Urgent").foregroundStyle(.orange) }
                                Spacer()
                                Text(note.createdAt, format: .dateTime.month().day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text(verbatim: note.body).textSelection(.enabled)
                            if note.attempted {
                                Text("Delivery started. Check the conversation before dismissing this message.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            HStack {
                                Button("Dismiss") { Task { await perform(.dismiss(note.id)) } }
                                Spacer()
                                if !note.attempted {
                                    Button("Send to Agent…") { sending = note }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(model.snapshot?.canStartTurn != true || model.isSending)
                                }
                            }
                            Divider()
                        }
                    }
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(width: 550, height: 450)
        #endif
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task { await perform(.list) }
        .alert("Send this message to the cloud agent?", isPresented: Binding(
            get: { sending != nil }, set: { if !$0 { sending = nil } }
        ), presenting: sending) { note in
            Button("Cancel", role: .cancel) {}
            Button("Send") { Task { await perform(.deliver(note.id)) } }
        } message: { note in
            Text("This sends the message from \(note.sender) to the provider and may start a billable turn.")
        }
    }

    private func perform(_ request: CloudTeamRequest) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        switch await model.reviewTeamInbox(request) {
        case .notes(let updated): notes = updated
        case .failure(let message): notes = []; problem = message
        case .unavailable: notes = []; problem = "Inbox unavailable. Reopen Cloud Chat and check the conversation before retrying."
        }
    }
}
