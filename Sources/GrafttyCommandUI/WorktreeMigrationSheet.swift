import SwiftUI
import GrafttyProtocol

/// Both viewers relay the same channel-scoped requests. Only the two hosts persist history.
public struct WorktreeMigrationSheet: View {
    public enum Destination {
        case checkout(String)
        case firstCheckout(RemoteProjectSetup)
    }

    /// Capture both endpoints at the menu action. A later sidebar snapshot must not retarget an open picker.
    public struct Request: Identifiable {
        public let id = UUID()
        let host: String
        let source: RemoteProjectSetupSheet.CopySource
        let origin: String
        let destination: Destination
        let initialWorktreePath: String?
        let open: OpenProjectSetupChannel
        let didMove: (String) -> Void

        public init(host: String, source: RemoteProjectSetupSheet.CopySource, origin: String, destination: Destination,
                    initialWorktreePath: String? = nil,
                    open: @escaping OpenProjectSetupChannel, didMove: @escaping (String) -> Void) {
            self.host = host
            self.source = source
            self.origin = origin
            self.destination = destination
            self.initialWorktreePath = initialWorktreePath
            self.open = open
            self.didMove = didMove
        }
    }

    private let request: Request
    @Environment(\.dismiss) private var dismiss
    @State private var trees: [ConversationWorktree] = []
    @State private var configurationProviders = Set<TeamHookRuntime>()
    @State private var overwriteExistingSkills = false
    @State private var selected: String?
    @State private var error: String?
    @State private var skippedSkills = SkippedSkillsNotice()
    @State private var git: String?
    @State private var rows: [NativeConversation] = []
    @State private var states: [String: WorktreeConversationMigration.State] = [:]
    @State private var task: Task<Void, Never>?
    @State private var finished = false
    @State private var destinationWorktree: ConversationWorktree?
    @State private var loadAttempt = 0

    public init(request: Request) { self.request = request }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Move a worktree to " + request.host).font(.headline)
            Picker("Worktree on " + request.source.name, selection: $selected) {
                Text("Choose a worktree").tag(String?.none)
                ForEach(trees) { tree in
                    Text(tree.branch + " · " + tree.path + (tree.isParentCopy ? " · saved parent copy" : "")).tag(Optional(tree.id))
                }
            }.disabled(task != nil)
            if selectedTree?.isParentCopy == true {
                Text("Graftty restores the saved conversations to " + request.host + ". A conversation can resume when its previous writer hands it off.")
            } else {
                Text("Graftty copies committed Git history and stops each supported source agent before resuming its conversation on " + request.host + ". Commit any local changes you need first.")
            }
            if case .checkout = request.destination {
                ForEach(TeamHookRuntime.allCases, id: \.self) { provider in
                    Toggle("Use " + provider.displayName + " configuration from " + request.source.name,
                           isOn: Binding(get: { configurationProviders.contains(provider) }, set: { selected in
                               if selected { configurationProviders.insert(provider) } else { configurationProviders.remove(provider) }
                           })).disabled(task != nil)
                }
                if !configurationProviders.isEmpty {
                    Toggle("Overwrite changed skills on " + request.host, isOn: $overwriteExistingSkills)
                        .disabled(task != nil)
                }
            }
            if let git { Text(git).font(.callout) }
            if !rows.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(rows) { row in
                            VStack(alignment: .leading) {
                                Text(row.name + " · " + row.providerLabel).bold()
                                if let identifier = row.sessionID ?? row.assignmentID?.uuidString ?? row.historyRecordID {
                                    Text(identifier).font(.caption).textSelection(.enabled)
                                }
                                if let progress = row.copyProgress {
                                    Text("Backup received \(progress.received.formatted()) · commit \(progress.sourceCommit.prefix(12))")
                                        .font(.caption)
                                    if let active = progress.writerActive {
                                        Text(active ? "Source reported an active writer at backup" : "Source reported no active writer at backup").font(.caption)
                                    }
                                    if let failure = progress.latestFailure {
                                        Text("Latest backup attempt failed. " + failure).font(.caption)
                                    }
                                }
                                Text(status(states[row.id]))
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 280)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            SkippedSkillsNoticeView(skippedSkills)
            HStack {
                if task != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(task != nil ? "Stop Migration" : destinationWorktree == nil ? "Close" : "Open Worktree") {
                    if let task {
                        task.cancel()
                    } else {
                        dismiss()
                        if let destinationWorktree { request.didMove(destinationWorktree.path) }
                    }
                }
                if trees.isEmpty, error != nil {
                    Button("Reload Worktrees") { error = nil; loadAttempt += 1 }
                } else if !finished || error != nil || states.values.contains(where: { $0 != .resumed }) {
                    Button(finished ? "Retry Migration" : "Move and Resume") {
                        task = Task { await migrate() }
                    }.disabled(task != nil || selected == nil)
                }
            }
        }
        .padding(20)
        .onChange(of: selected) {
            rows = []
            states = [:]
            git = nil
            destinationWorktree = nil
            finished = false
            error = nil
        }
        .task(id: loadAttempt) {
            do {
                trees = try await WorktreeConversationMigration.choices(repository: request.source.repositoryID,
                    origin: request.origin, source: request.source.open())
                selected = Self.initialSelection(in: trees, matchingPath: request.initialWorktreePath)
                if trees.isEmpty {
                    error = "This project has no worktrees available to move."
                } else if request.initialWorktreePath != nil, selected == nil {
                    error = "The selected worktree is no longer available to move."
                }
            } catch { self.error = error.localizedDescription }
        }
        .onDisappear { task?.cancel() }
        .interactiveDismissDisabled(task != nil)
        #if os(macOS)
        .frame(width: 530)
        #endif
    }

    private func status(_ state: WorktreeConversationMigration.State?) -> String {
        switch state {
        case .copying: "Copying native history…"
        case .copied: "History copied. Checking native resume…"
        case .resumed: "Resumed on " + request.host
        case .failed(let message): message
        case .copiedOnly(let message): "History copied. " + message
        case .waiting, nil: "Waiting"
        }
    }

    private var selectedTree: ConversationWorktree? { trees.first { $0.id == selected } }

    static func initialSelection(in trees: [ConversationWorktree], matchingPath path: String?) -> String? {
        if let path {
            if let live = trees.first(where: { !$0.isParentCopy && $0.path == path }) {
                return live.id
            }
            return trees.first(where: { $0.path == path })?.id
        }
        return trees.count == 1 ? trees[0].id : nil
    }

    @MainActor private func migrate() async {
        guard let tree = selectedTree else { task = nil; return }
        error = nil
        rows = []
        states = [:]
        destinationWorktree = nil
        git = nil
        defer { task = nil; finished = true }
        do {
            let send = try await request.open()
            let from = try await request.source.open()
            let repo: RemoteRepositoryInfo
            switch request.destination {
            case .checkout(let destinationRepository):
                let reply = try await WorktreeConversationMigration.check(send(.listRepositories))
                guard case .repositories(let repos) = reply,
                      let target = repos.first(where: { $0.id == destinationRepository && $0.originKey == request.origin }) else {
                    throw WorktreeConversationMigration.Failure("The selected destination project changed.")
                }
                repo = target
                if !configurationProviders.isEmpty || repo.supportsRunnerEnvironment == true {
                    let providers = configurationProviders
                    let copyClaude = providers.contains(.claude)
                    let overwrite = overwriteExistingSkills
                    let skipped = try await RemoteProjectSetupSheet.configure(
                        to: repo, from: request.source, origin: request.origin, providers: providers,
                        copyClaude: copyClaude, overwriteExistingSkills: overwrite, destination: send)
                    let onOverwrite: (@MainActor () async throws -> [ClaudeProfileSkippedSkill])?
                    if overwrite || providers.isEmpty {
                        onOverwrite = nil
                    } else {
                        onOverwrite = {
                            try await RemoteProjectSetupSheet.configure(
                                to: repo, from: request.source, origin: request.origin, providers: providers,
                                copyClaude: copyClaude, overwriteExistingSkills: true, destination: send)
                        }
                    }
                    await skippedSkills.acknowledge(skipped, onOverwrite: onOverwrite)
                    try Task.checkCancellation()
                }
            case .firstCheckout(let setup):
                let response = try await ProjectHistoryCopy.run(repositoryID: request.source.repositoryID, sourceName: request.source.name, setup: setup,
                    openSource: { from }, destination: { try await send(.projectSetup($0)) })
                guard case .repositories(let repos) = try WorktreeConversationMigration.check(response), repos.count == 1 else {
                    throw WorktreeConversationMigration.Failure("The destination did not return a checkout.")
                }
                repo = repos[0]
                if setup.copyClaudeProfile == true || repo.supportsRunnerEnvironment == true {
                    let providers: Set<TeamHookRuntime> = setup.copyProviderPlugins == true ? setup.agents : []
                    let copyClaude = setup.copyClaudeProfile == true
                    let overwrite = setup.overwriteExistingSkills == true
                    let skipped = try await RemoteProjectSetupSheet.configure(
                        to: repo, from: request.source, origin: request.origin, providers: providers,
                        copyClaude: copyClaude, overwriteExistingSkills: overwrite, destination: send)
                    let onOverwrite: (@MainActor () async throws -> [ClaudeProfileSkippedSkill])?
                    if overwrite || providers.isEmpty {
                        onOverwrite = nil
                    } else {
                        onOverwrite = {
                            try await RemoteProjectSetupSheet.configure(
                                to: repo, from: request.source, origin: request.origin, providers: providers,
                                copyClaude: copyClaude, overwriteExistingSkills: true, destination: send)
                        }
                    }
                    await skippedSkills.acknowledge(skipped, onOverwrite: onOverwrite)
                    try Task.checkCancellation()
                }
            }
            try await WorktreeConversationMigration.run(tree: tree, repository: repo, source: from, destination: send,
                gitReady: { commit, target in
                    destinationWorktree = target
                    git = "Git ready at " + String(commit.prefix(12))
                }, update: { row, state in
                    if states[row.id] == nil { rows.append(row) }
                    states[row.id] = state
                })
            if rows.isEmpty { git = (git ?? "") + ". No native conversations were found." }
        } catch is CancellationError {
            error = "Migration stopped. You can retry the unfinished sessions."
            for row in rows {
                switch states[row.id] {
                case .copying: states[row.id] = .failed("Transfer interrupted. Retry to check the destination.")
                case .copied: states[row.id] = .copiedOnly("Native resume was interrupted.")
                default: break
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}
