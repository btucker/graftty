import SwiftUI
import GrafttyProtocol

/// Shared first-checkout confirmation for Mac and mobile. Selecting a host
/// only presents this form. The request starts when the user confirms.
public struct RemoteProjectSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    let host: String
    let project: String
    let originKey: String?
    let send: (RemoteProjectSetup) async throws -> WorktreeManagementResponse
    let ready: (RemoteRepositoryInfo, Set<TeamHookRuntime>) -> Void
    @State private var origin: String
    @State private var agents: Set<TeamHookRuntime> = []
    @State private var busy = false
    @State private var error: String?

    public init(host: String, project: String, originKey: String?,
                send: @escaping (RemoteProjectSetup) async throws -> WorktreeManagementResponse,
                ready: @escaping (RemoteRepositoryInfo, Set<TeamHookRuntime>) -> Void) {
        self.host = host
        self.project = project
        self.originKey = originKey
        self.send = send
        self.ready = ready
        _origin = State(initialValue: RemoteProjectSetup.suggestedOrigin(originKey))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set up \(project) on \(host)?").font(.headline)
            Text("Graftty will clone the repository using this host’s Git credentials.")
            TextField("Git origin (HTTPS or SSH)", text: $origin).textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Text("Install missing agents").font(.subheadline.weight(.medium))
            ForEach(TeamHookRuntime.allCases, id: \.self) { agent in
                Toggle(agent.displayName, isOn: Binding(get: { agents.contains(agent) }, set: { selected in
                    if selected { agents.insert(agent) } else { agents.remove(agent) }
                }))
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Set Up Project") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        #if os(macOS)
        .frame(width: 440)
        #endif
    }

    @MainActor private func submit() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let setup = RemoteProjectSetup(origin: origin.trimmingCharacters(in: .whitespacesAndNewlines),
                                           agents: agents, expectedOriginKey: originKey)
            switch try await send(setup) {
            case .repositories(let repositories) where repositories.count == 1:
                dismiss()
                ready(repositories[0], agents)
            case .error(let code, let message, _, _):
                error = code == "malformed-request" ? "Update Graftty on the host to set up this project." : message
            default: error = "The host did not return the prepared checkout."
            }
        } catch {
            self.error = "Couldn’t finish setup on \(host). Check the connection and that the host runs a version of Graftty with project setup. \(error.localizedDescription)"
        }
    }
}
