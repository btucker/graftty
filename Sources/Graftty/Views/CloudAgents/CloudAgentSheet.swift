import SwiftUI
import GrafttyKit
import GrafttyCommandUI

/// Shared entry points keep setup, connection management, and cloud Chat in
/// the same sheet regardless of which window or worktree initiated them.
struct CloudPresentation: Identifiable {
    var id: UUID { route.id }
    let route: CloudRoute
    let worktree: WorktreeEntry?
    let session: CloudSession?

    init(_ config: CloudConnection? = nil, worktree: WorktreeEntry? = nil, session: CloudSession? = nil) {
        self.worktree = worktree
        self.session = session
        route = CloudRoute(connection: config, path: worktree?.path)
    }
}

struct CloudConnectionRows: View {
    @ObservedObject private var library = CloudLibrary.shared
    var worktree: WorktreeEntry?
    let present: (CloudPresentation) -> Void

    var body: some View {
        ForEach(library.connections) { config in
            HStack {
                Image(systemName: "cloud")
                VStack(alignment: .leading, spacing: 2) {
                    Text(config.name).lineLimit(1)
                    Text(config.platform).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let worktree {
                    Button("Launch…") { present(CloudPresentation(config, worktree: worktree)) }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                Button("Manage…") { present(CloudPresentation(config)) }
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        Button { present(CloudPresentation(worktree: worktree)) } label: {
            Label("Add Cloud Connection…", systemImage: "cloud.badge.plus")
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct CloudAgentMenuItems: View {
    @ObservedObject private var library = CloudLibrary.shared
    let worktree: WorktreeEntry
    let present: (CloudPresentation) -> Void

    var body: some View {
        Menu {
            ForEach(library.connections) { config in
                Button("\(config.name) · \(config.platform)") { present(CloudPresentation(config, worktree: worktree)) }
            }
            Button("Add Cloud Connection…") { present(CloudPresentation(worktree: worktree)) }
            let sessions = library.sessions.filter { $0.path == worktree.path }
            if !sessions.isEmpty {
                Section("Resume cloud chat") {
                    ForEach(sessions) { session in
                        if let config = library.connections.first(where: { $0.id == session.connectionID }) {
                            let count = session.teamInboxCount ?? 0
                            let label = count > 0 ? " · Inbox (\(count))" : ""
                            Button("\(session.name) · \(config.name)\(label)") {
                                present(CloudPresentation(config, worktree: worktree, session: session))
                            }
                        }
                    }
                }
            }
        } label: { Label("Cloud Agents", systemImage: "cloud") }
    }
}

struct CloudAgentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = CloudLibrary.shared
    @ObservedObject private var cloudAgents = CloudAgentStore.shared
    let presentation: CloudPresentation
    @State private var config: CloudConnection
    @State private var step: CloudRoute.Step
    @State private var key = ""
    @State private var busy: String?
    @State private var launching = false
    @State private var problem: String?
    @State private var profileChecked = false
    @State private var workspaces: [CloudResource] = []
    @State private var agents: [CloudResource] = []
    @State private var environments: [CloudResource] = []
    @State private var session: CloudSession?
    @State private var removing = false
    @State private var forgetting: CloudSession?

    init(_ presentation: CloudPresentation) {
        self.presentation = presentation
        _step = State(initialValue: presentation.route.step)
        _config = State(initialValue: presentation.route.connection ?? CloudConnection())
        _session = State(initialValue: presentation.session)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                AgentProviderIcon(provider: config.isCodex ? "codex" : "claude")
                    .foregroundStyle(config.isCodex ? Color.primary : Color.orange)
                Text(session?.name ?? title).font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy != nil || launching)
            }.padding()
            Divider()
            if let session {
                CloudChatPanel(config: config, session: session) { self.session = nil }
                    .id(session.id)
            } else if step == .launch, let worktree = presentation.worktree {
                CloudLaunchForm(config: config, worktree: worktree, busy: $launching) { session = $0 }
            } else {
                Form {
                    if step == .connect { connectionForm } else { defaultsForm }
                    if let problem {
                        Text(problem).foregroundStyle(.red).textSelection(.enabled)
                        if step == .defaults { Button("Retry Connection", action: testConnection) }
                    }
                }.formStyle(.grouped).disabled(busy != nil)
                Divider()
                HStack {
                    if let busy { ProgressView().controlSize(.small); Text(busy).font(.caption) }
                    Spacer()
                    if step == .connect {
                        Button("Test Connection") { testConnection() }
                            .disabled(!ready).keyboardShortcut(.defaultAction)
                    } else {
                        if presentation.route.connection == nil {
                            Button("Back") { step = .connect; problem = nil }
                        }
                        Button("Save Connection") { save() }.keyboardShortcut(.defaultAction)
                            .disabled(config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                      (!config.isCodex && (config.agent.isEmpty || config.environment.isEmpty)))
                    }
                }.padding().disabled(busy != nil)
            }
        }
        .frame(width: session == nil ? 580 : 720, height: 620)
        .interactiveDismissDisabled(busy != nil || launching)
        .confirmationDialog("Remove \(config.name) and its saved session links?", isPresented: $removing) {
            Button("Remove Connection", role: .destructive) {
                Task {
                    do { try await library.remove(config); dismiss() }
                    catch { problem = error.localizedDescription }
                }
            }
        } message: {
            Text("This deletes all team inboxes and pending messages for this connection. Cloud sessions will keep running and may incur charges.")
        }
        .confirmationDialog("Forget this session and delete its team inbox?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
        ), titleVisibility: .visible, presenting: forgetting) { item in
            Button("Forget and Delete Pending Messages", role: .destructive) { forget(item) }
        } message: { item in
            Text("This retires the team address for \(item.name). The cloud session keeps running.")
        }
    }

    private func forget(_ item: CloudSession) {
        Task {
            do { try await library.forget(item) }
            catch { problem = error.localizedDescription }
        }
    }

    private var title: String {
        switch step {
        case .connect: "Add Cloud Connection"
        case .defaults: "Cloud connection settings"
        case .launch: config.isCodex ? "Codex Cloud session" : "New Claude cloud agent"
        }
    }

    private var ready: Bool {
        !config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        (!config.isAWS || (!config.workspace.isEmpty && !config.region.isEmpty)) &&
        (config.isCodex || (config.auth == .profile ? !config.profile.isEmpty : !key.isEmpty))
    }

    @ViewBuilder private var connectionForm: some View {
        Section {
            TextField("Connection name", text: $config.name, prompt: Text("Engineering"))
            Picker("Platform", selection: Binding(get: { config.isAWS ? CloudConnection.Auth.profile : config.auth },
                                                  set: { config.auth = $0 })) {
                Text("Claude Platform on AWS").tag(CloudConnection.Auth.profile)
                Text("Direct Claude API").tag(CloudConnection.Auth.direct)
                Text("Codex Cloud").tag(CloudConnection.Auth.codex)
            }
            .onChange(of: config.auth) { _, _ in
                key = ""
                resetWorkspace()
            }
        }
        if config.isCodex {
            Section("Codex CLI") {
                Text("Graftty uses the current ChatGPT login on this Mac. Sign in from Terminal with codex login.")
                    .textSelection(.enabled)
                Text("Test Connection checks the CLI and sign-in locally. Codex checks environment access on launch.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if config.isAWS {
            Section("AWS workspace") {
                TextField("Region", text: $config.region)
                    .onChange(of: config.region) { resetWorkspace() }
                Picker("Authentication", selection: $config.auth) {
                    Text("AWS profile").tag(CloudConnection.Auth.profile)
                    Text("AWS API key").tag(CloudConnection.Auth.awsKey)
                }
                if config.auth == .profile {
                    TextField("AWS CLI profile", text: $config.profile)
                        .onChange(of: config.profile) { resetWorkspace() }
                    Button("Check AWS Profile…") {
                        let client = CloudClient(config)
                        profileChecked = false
                        workspaces = []
                        perform("Checking AWS credentials…") {
                            try await client.checkAWSProfile()
                            profileChecked = true
                            busy = "Loading Claude workspaces…"
                            workspaces = try await client.awsWorkspaces()
                            if config.workspace.isEmpty, workspaces.count == 1 { config.workspace = workspaces[0].id }
                            if workspaces.isEmpty {
                                problem = "No active Claude workspaces found in this region. Check the region or enter a workspace ID manually."
                            }
                        }
                    }.disabled(config.profile.isEmpty || config.region.isEmpty)
                    if profileChecked {
                        Label("Credentials found. Test Connection checks workspace access.", systemImage: "checkmark.circle")
                            .font(.caption)
                    } else {
                        Text("Check AWS Profile lists Claude workspaces in this region. It may verify credentials with AWS STS or open AWS login or SSO.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if workspaces.isEmpty {
                    TextField("Workspace ID", text: $config.workspace,
                              prompt: Text(config.auth == .profile && !profileChecked ? "Check AWS Profile or enter an ID" : "wrkspc_…"))
                } else {
                    resourcePicker("Workspace", options: workspaces, choice: $config.workspace, showFullID: true)
                    Button("Enter Workspace ID Manually") { workspaces = [] }
                }
            }.onChange(of: config.workspace) {
                config.agent = ""
                config.environment = ""
            }
        }
        if config.usesKeychain {
            Section {
                SecureField(config.auth == .direct ? "Claude API key" : "AWS-issued Claude Platform key", text: $key)
            } footer: { Text("Graftty saves the key in this Mac’s Keychain.") }
        }
        if !config.isCodex {
            Section {
                Text("Testing checks for Anthropic’s ant CLI and installs it with Homebrew if needed. It lists available agents and environments without starting a session.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var defaultsForm: some View {
        Section(config.platform) {
            TextField("Name", text: $config.name)
            if config.isAWS {
                LabeledContent("Workspace", value: config.workspace)
                LabeledContent("Region", value: config.region)
                if config.auth == .profile { LabeledContent("AWS profile", value: config.profile) }
            }
            if config.isCodex {
                TextField("Environment ID", text: $config.environment, prompt: Text("Automatic"))
                Text("Leave blank to let Codex infer a project from the worktree’s GitHub origin. A saved environment ID applies to new threads only.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                if presentation.route.connection != nil {
                    Button("Refresh Agents and Environments", action: testConnection)
                }
                resourcePicker("Agent", options: agents, choice: $config.agent)
                resourcePicker("Cloud environment", options: environments, choice: $config.environment)
            }
            Toggle("Allow paired devices to view and reply", isOn: $config.allowPaired)
            if config.allowPaired {
                Text(config.isCodex
                     ? "Paired devices can read observed turns and send follow-ups using this Mac’s Codex login."
                     : "Includes existing chats, shared excerpts and tool approvals. Credentials stay on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if config.isAWS {
                Text("AWS requires a reply after six hours without input. Open Chat to see the reminder.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if presentation.route.connection != nil {
            worktreeListSection
            Section("Saved sessions") {
                ForEach(library.sessions.filter { $0.connectionID == config.id }) { item in
                    HStack {
                        Button(item.name) { session = item }
                        Spacer()
                        Button(item.teamInboxID == nil ? "Forget" : "Forget…") {
                            if item.teamInboxID == nil { forget(item) }
                            else { forgetting = item }
                        }
                    }.help("Forget this link. The cloud session keeps running.")
                }
                Button("Remove Connection…", role: .destructive) { removing = true }
            }
        }
    }

    /// Which of the connection's agents appear in the sidebar. Changes apply at once.
    @ViewBuilder private var worktreeListSection: some View {
        let listed = cloudAgents.agents(connectionID: config.id)
        let known = Set(listed.map(\.id))
        let choices = listed + agents.filter { !known.contains($0.id) }.map { (id: $0.id, name: $0.name) }
        let hidden = cloudAgents.hiddenRows(connectionID: config.id)
        let failure = cloudAgents.failures[config.id]
        if !choices.isEmpty || !hidden.isEmpty || failure != nil {
            Section("Show in worktree list") {
                if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
                ForEach(choices, id: \.id) { agent in
                    Toggle(agent.name, isOn: Binding(
                        get: { cloudAgents.isAgentShown(agent.id, connectionID: config.id) },
                        set: { cloudAgents.setAgent(agent.id, shown: $0, connectionID: config.id) }))
                }
            }
        }
        if !hidden.isEmpty {
            Section("Hidden") {
                ForEach(hidden, id: \.id) { row in
                    HStack {
                        Text(row.name)
                        Spacer()
                        Button("Show") { cloudAgents.setHidden(false, id: row.id) }
                    }
                }
            }
        }
    }

    private func resourcePicker(_ title: String, options: [CloudResource], choice: Binding<String>,
                                showFullID: Bool = false) -> some View {
        Picker(title, selection: choice) {
            Text("Choose…").tag("")
            if !choice.wrappedValue.isEmpty, !options.contains(where: { $0.id == choice.wrappedValue }) {
                Text(choice.wrappedValue).tag(choice.wrappedValue)
            }
            ForEach(options) { option in
                let fullLabel = option.name == option.id ? option.id : "\(option.name) · \(option.id)"
                Text(showFullID ? fullLabel : option.label).tag(option.id)
            }
        }
    }

    private func perform(_ status: String, _ action: @escaping @MainActor () async throws -> Void) {
        busy = status
        problem = nil
        Task { @MainActor in
            defer { busy = nil }
            do { try await action() } catch { problem = error.localizedDescription }
        }
    }

    private func resetWorkspace() {
        profileChecked = false
        workspaces = []
        config.workspace = ""
        problem = nil
    }

    private func testConnection() {
        if config.isCodex {
            perform("Checking Codex CLI and ChatGPT login…") {
                try await CodexCloudCLI.check(environment: step == .connect ? "" : config.environment)
                step = .defaults
            }
            return
        }
        perform("Checking ant and installing if needed…") {
            try await AnthropicCLI.shared.ensureInstalled()
            busy = "Checking workspace…"
            let client = CloudClient(config, unsavedKey: presentation.route.connection == nil ? key : nil)
            agents = try await client.resources(.agents)
            environments = try await client.resources(.environments)
            guard !agents.isEmpty, !environments.isEmpty else {
                throw ProviderError("Create an agent and cloud environment in Claude Console, then retry.")
            }
            if presentation.route.connection == nil {
                if !agents.contains(where: { $0.id == config.agent }) { config.agent = agents.count == 1 ? agents[0].id : "" }
                if !environments.contains(where: { $0.id == config.environment }) {
                    config.environment = environments.count == 1 ? environments[0].id : ""
                }
            }
            step = .defaults
        }
    }

    private func save() {
        do {
            try library.save(config, key: key, replacing: presentation.route.connection)
            key = ""
            if presentation.worktree != nil { step = .launch } else { dismiss() }
        } catch { problem = error.localizedDescription }
    }
}
