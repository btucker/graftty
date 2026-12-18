import SwiftUI
import AppKit
import UniformTypeIdentifiers
import GrafttyKit
import GrafttyCommandUI
import GrafttyProtocol

private struct CloudRoleKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (String) async -> String?)? = nil
}

extension EnvironmentValues {
    var cloudRole: (@MainActor @Sendable (String) async -> String?)? {
        get { self[CloudRoleKey.self] }
        set { self[CloudRoleKey.self] = newValue }
    }
}

struct CloudLaunchForm: View {
    @Environment(\.cloudRole) private var loadRole
    @State private var role: String?
    let config: CloudConnection
    let worktree: WorktreeEntry
    let started: (CloudSession) -> Void
    @State private var draft: CloudLaunch
    @State private var name: String
    @State private var linking = false
    @State private var thread = ""
    @State private var checkout = false
    @State private var local = ""
    @State private var stores: [CloudResource] = []
    @State private var storeName = ""
    @State private var memoryError: String?
    @State private var problem: String?
    @Binding private var busy: Bool
    @State private var reviewing = false
    @State private var creating = false

    init(config: CloudConnection, worktree: WorktreeEntry, busy: Binding<Bool>, started: @escaping (CloudSession) -> Void) {
        self.config = config
        self.worktree = worktree
        _busy = busy
        _name = State(initialValue: config.isCodex ? "Codex" : "Claude")
        self.started = started
        var input = CloudLaunch(connectionID: config.id)
        input.branch = worktree.branch
        _draft = State(initialValue: input)
    }

    private var launch: CloudLaunch {
        var input = draft
        if !checkout { input.repository = ""; input.githubToken = "" }
        if !local.isEmpty { input.excerpts = [local] }
        return input
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                sessionSection
                if !linking { localMemory }
                if !config.isCodex { managedStores }
                if reviewing {
                    Text(config.isCodex
                         ? "This turn uses your current Codex account. Closing Chat leaves the cloud thread running."
                         : "This session uses billable tokens and runtime. Closing Chat leaves the session running.")
                    if config.allowPaired { Text("Paired devices with Chat access can see this task and the included excerpts.") }
                }
                if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            }.formStyle(.grouped).disabled(busy)
            Divider()
            HStack {
                if busy { ProgressView().controlSize(.small); Text(config.isCodex ? "Starting Codex Cloud…" : "Checking ant and starting session…") }
                Spacer()
                if linking {
                    Button("Link Thread") {
                        do {
                            started(try CloudLibrary.shared.linkCodexThread(thread, config: config, path: worktree.path, name: name))
                        } catch { problem = error.localizedDescription }
                    }.keyboardShortcut(.defaultAction).disabled(UUID(uuidString: thread) == nil || name.isEmpty)
                } else if reviewing {
                    Button("Back") { reviewing = false; problem = nil }
                    Button("Start Agent", action: start).keyboardShortcut(.defaultAction)
                } else {
                    Button("Review Launch") { reviewing = true }
                        .disabled(creating || draft.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  name.isEmpty || (checkout && (CloudLaunch.githubURL(draft.repository) == nil || draft.branch.isEmpty)))
                }
            }.padding().disabled(busy)
        }
        .task(id: worktree.path) {
            role = await loadRole?(worktree.path)
        }
        .task {
            if let output = try? await CLIRunner().run(command: "git", args: ["remote","get-url","origin"],
                                                        at: worktree.path, timeout: .seconds(5)),
               let url = CloudLaunch.githubURL(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)),
               !reviewing, draft.repository.isEmpty {
                draft.repository = url
            }
            guard !config.isCodex else { return }
            do {
                let fetched = try await CloudClient(config).resources(.memoryStores)
                stores = fetched + stores.filter { store in !fetched.contains { $0.id == store.id } }
            }
            catch { memoryError = error.localizedDescription }
        }
    }

    private var sessionSection: some View {
        Section(config.name) {
            if config.isCodex {
                if !reviewing {
                    Picker("Codex Cloud", selection: $linking) {
                        Text("New thread").tag(false)
                        Text("Link existing").tag(true)
                    }.pickerStyle(.segmented)
                    .onChange(of: linking) { _, _ in problem = nil }
                }
                if !linking {
                    LabeledContent("Environment", value: config.environment.isEmpty ? "Automatic from GitHub origin" : config.environment)
                    if config.environment.isEmpty, !draft.repository.isEmpty {
                        LabeledContent("Origin", value: draft.repository)
                    }
                    Text("Codex uses its cloud checkout. Local edits and unpushed commits stay on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                LabeledContent(config.platform, value: worktree.branch)
            }
            if reviewing {
                LabeledContent("Session", value: name)
                if !config.isCodex {
                    LabeledContent("Agent", value: config.agent)
                    LabeledContent("Environment", value: config.environment)
                }
                Text(draft.task).textSelection(.enabled)
            } else {
                TextField("Session name", text: $name)
                if linking {
                    TextField("Thread UUID", text: $thread)
                    Text("Linking saves the thread ID on this Mac. Codex checks access on the first follow-up. Earlier messages stay in Codex.")
                        .font(.caption).foregroundStyle(.secondary)
                    if config.allowPaired { Text("Paired devices can send follow-ups to this thread.") }
                } else {
                    TextField("Task", text: $draft.task, axis: .vertical).lineLimit(3...8)
                    if !config.isCodex { Toggle("Check out a GitHub branch", isOn: $checkout) }
                }
            }
            if checkout {
                if reviewing {
                    LabeledContent("GitHub", value: draft.repository)
                    LabeledContent("Branch", value: draft.branch)
                    if !draft.githubToken.isEmpty { Text("A GitHub token will be sent for this repository.") }
                } else {
                    TextField("GitHub repository", text: $draft.repository, prompt: Text("https://github.com/owner/repo"))
                    TextField("Pushed branch", text: $draft.branch)
                    SecureField("GitHub token (optional)", text: $draft.githubToken)
                    Text("The cloud checkout excludes local edits and unpushed commits. For a private repository, provide a scoped token for this launch only.").font(.caption)
                }
            } else if reviewing && !config.isCodex {
                Text("No repository will be attached.")
            }
        }
    }

    private var localMemory: some View {
        Section {
            if !reviewing {
                HStack {
                    if let brief = worktree.brief {
                        Button("Add Graftty Context") {
                            append(([brief.title, brief.context ?? "", brief.completed, brief.next] + brief.decisions)
                                .filter { !$0.isEmpty }.joined(separator: "\n"))
                        }
                    }
                    Button("Choose MEMORY.md…", action: importNotes)
                    Spacer()
                    Button("Clear") { local = "" }.disabled(local.isEmpty)
                }
                if let role, !role.isEmpty {
                    Button("Add Shared Role Instructions") {
                        append("Graftty role instructions for this session:\n" + role)
                    }
                    .help("Copy applicable GRAFTTY.md sections above the Private heading for review. This does not register the agent with the team.")
                }
                TextField("Optional excerpts to send", text: $local, axis: .vertical).lineLimit(2...8)
            } else {
                Text(local.isEmpty ? "No local excerpts" : local).textSelection(.enabled)
            }
        } header: { Text("Local memory") }
          footer: { Text("Only the text shown here is copied to the session. Local memory files stay unchanged.") }
    }

    private var managedStores: some View {
        Section("Managed memory stores") {
            ForEach(stores) { store in
                if reviewing {
                    if let access = draft.stores[store.id], access != .off {
                        LabeledContent(store.label, value: access == .read ? "Read only" : "Read & write")
                    }
                } else {
                    Picker(store.label, selection: Binding(get: { draft.stores[store.id] ?? .off },
                        set: { draft.stores[store.id] = $0 })) {
                        Text("Off").tag(CloudLaunch.Access.off)
                        Text("Read only").tag(CloudLaunch.Access.read)
                        Text("Read & write").tag(CloudLaunch.Access.write)
                    }
                }
            }
            if reviewing {
                if draft.stores.values.allSatisfy({ $0 == .off }) { Text("No stores attached") }
            } else {
                if let memoryError { Text(memoryError).foregroundStyle(.secondary) }
                HStack {
                    TextField("New store name", text: $storeName)
                    Button("Create Store", action: createStore).disabled(creating || storeName.isEmpty)
                }
            }
            if draft.stores.values.contains(.write) {
                Label(launch.sharesWithWritableStore
                      ? "Claude can copy local excerpts into writable stores for other sessions to read."
                      : "Changes to writable stores persist across sessions.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func append(_ text: String) {
        local += (local.isEmpty ? "" : "\n\n") + text
    }

    private func importNotes() {
        let panel = NSOpenPanel()
        panel.title = "Choose local memory to review"
        panel.showsHiddenFiles = true
        panel.allowedContentTypes = [.plainText, .text]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: 65537) ?? Data()
            guard data.count <= 65536, let text = String(data: data, encoding: .utf8) else {
                throw ProviderError("Choose a UTF-8 text file up to 64 KB, or paste a shorter excerpt.")
            }
            append(text)
        } catch { problem = error.localizedDescription }
    }

    private func createStore() {
        creating = true
        let requested = storeName
        Task {
            defer { creating = false }
            do {
                let store = try await CloudClient(config).createStore(requested)
                if !stores.contains(where: { $0.id == store.id }) { stores.append(store) }
                storeName = ""
                memoryError = nil
            } catch { memoryError = error.localizedDescription }
        }
    }

    private func start() {
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                started(try await CloudLibrary.shared.launch(launch, config: config, path: worktree.path,
                                                             name: name, stores: stores))
            } catch {
                reviewing = false
                problem = error.localizedDescription
            }
        }
    }
}

struct CloudChatPanel: View {
    @ObservedObject private var library = CloudLibrary.shared
    @State private var changingInbox = false
    @State private var confirmInbox: CloudSession?

    private var currentSession: CloudSession? {
        library.sessions.first { $0.id == session.id && $0.path == session.path }
    }
    let config: CloudConnection
    let session: CloudSession
    let back: () -> Void
    @State private var files: [CloudResource] = []
    @State private var showingFiles = false
    @State private var problem: String?
    @State private var model: AgentChatModel
    @State private var requestedItem: String?
    @State private var preview: ImagePreviewStore.Preview?
    @State private var profile = ""
    @State private var editingProfile = false

    init(config: CloudConnection, session: CloudSession, back: @escaping () -> Void) {
        self.config = config
        self.session = session
        self.back = back
        _model = State(initialValue: AgentChatModel(allowsSteering: !config.isCodex))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Back", action: back)
                Label(config.name, systemImage: "cloud")
                Spacer()
                if let count = currentSession?.teamInboxCount {
                    CloudTeamInboxButton(model: model, count: count)
                }
                Menu("Session") {
                    if let address = currentSession?.teamAddress {
                        Button("Copy Team Address") { copy(address) }
                    }
                    Button(currentSession?.teamInboxID == nil ? "Enable Team Inbox…" : "Disable Team Inbox…") {
                        confirmInbox = currentSession
                    }
                    .disabled(changingInbox || currentSession == nil)
                    Divider()
                    if let lines = session.memory {
                        Section("Memory at launch") {
                            ForEach(lines.indices, id: \.self) { Text(lines[$0]) }
                        }
                    }
                    Button("Copy Session ID") { copy(session.sessionID) }
                    if config.auth == .direct {
                        Button("Copy ant Connect Command") { copy("ant beta:sessions connect \(session.sessionID)") }
                    }
                }.fixedSize()
                if config.isCodex {
                    Button("Preview SSH…") {
                        profile = CloudLibrary.shared.sessions.first { $0.id == session.id }?.previewSSHProfile ?? ""
                        editingProfile = true
                    }
                    Button("Copy Resume Command") {
                        copy("codex resume --cloud \(session.sessionID)")
                    }.help("Paste in Terminal to review history or answer approvals in Codex.")
                } else {
                    Button("Session Files…") {
                        Task {
                            do {
                                files = try await CloudClient(config).files(session: session.sessionID)
                                showingFiles = true
                            } catch { problem = error.localizedDescription }
                        }
                    }
                    Button("Interrupt") {
                        Task {
                            do { try await CloudClient(config).interrupt(session.sessionID) }
                            catch { problem = error.localizedDescription }
                        }
                    }
                }
            }.padding(10)
            if let problem { Text(problem).foregroundStyle(.red) }
            AgentChatView(model: model, tabID: session.id, agentName: session.name,
                          connection: CloudLibrary.shared.chat(path: session.path, id: session.id, paired: false),
                          theme: .fallback, showTerminal: nil)
                .environment(\.openChatPreview, { requestedItem = $0 })
                .overlay { if requestedItem != nil { ProgressView("Loading preview…").padding().background(.regularMaterial) } }
                .task(id: requestedItem) {
                    guard let id = requestedItem else { return }
                    defer { if requestedItem == id { requestedItem = nil } }
                    problem = nil
                    do {
                        let offers = try await model.preparePreview(itemID: id)
                        guard let collection = RemoteOpenOffer.previewCollections(in: offers).first,
                              collection.offers == offers else { throw RemoteOpenStore.Failure.invalidFile }
                        let files = try await FilePreviewCollectionLoader.load(collection) { request in
                            guard case let .read(id, offset) = request else { throw RemoteOpenStore.Failure.invalidFile }
                            return .chunk(try await model.readPreview(id: id, offset: offset))
                        }
                        try Task.checkCancellation()
                        preview = .init(files: files)
                    } catch {
                        if !Task.isCancelled { problem = error.localizedDescription }
                    }
                }
        }
        .sheet(item: $preview) { item in
            VStack(spacing: 0) {
                FilePreviewTray(preview: item, onDismiss: { preview = nil }, onInteraction: { _ in }, isWindowed: true)
                Button("Done") { preview = nil }.keyboardShortcut(.cancelAction).padding(8)
            }.frame(minWidth: 640, minHeight: 480)
        }
        .confirmationDialog("Team Inbox", isPresented: Binding(
            get: { confirmInbox != nil }, set: { if !$0 { confirmInbox = nil } }
        ), titleVisibility: .visible, presenting: confirmInbox) { item in
            if item.teamInboxID == nil {
                Button("Enable Team Inbox") { changeInbox(true, for: item) }
            } else {
                Button("Disable and Delete Pending Messages", role: .destructive) { changeInbox(false, for: item) }
            }
        } message: { item in
            if item.teamInboxID == nil {
                Text("Agents in this project can queue messages for this session. You and paired viewers with Chat access can review, dismiss or send them. Sending may start a billable turn.")
            } else {
                Text("This retires the team address and removes its pending messages. Messages already sent stay in the cloud conversation.")
            }
        }
        .alert("Codex preview SSH profile", isPresented: $editingProfile) {
            TextField("Profile name", text: $profile)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                do {
                    try CloudLibrary.shared.setPreviewProfile(profile, for: session)
                    problem = nil
                } catch { problem = error.localizedDescription }
            }
        } message: {
            Text("In Codex Desktop, choose Set up SSH for this task. Enter that profile name to let this Mac fetch previews, including for paired viewers when sharing is on. Clear the name to disconnect.")
        }
        .sheet(isPresented: $showingFiles) {
            VStack {
                Text("Session files").font(.headline)
                if files.isEmpty { Text("No outputs yet. Ask Claude to save a patch in /mnt/session/outputs/.") }
                List(files) { file in
                    HStack {
                        Text(file.name)
                        Spacer()
                        Button("Save…") { save(file) }
                    }
                }
                Button("Done") { showingFiles = false }
            }.padding().frame(width: 460, height: 320)
        }
    }

    private func changeInbox(_ enabled: Bool, for item: CloudSession) {
        guard !changingInbox else { return }
        changingInbox = true
        Task {
            defer { changingInbox = false }
            do {
                try await library.setTeamInbox(enabled, for: item)
                problem = nil
            } catch { problem = error.localizedDescription }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func save(_ file: CloudResource) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await CloudClient(config).download(file, to: url)
            } catch { showingFiles = false; problem = error.localizedDescription }
        }
    }
}
