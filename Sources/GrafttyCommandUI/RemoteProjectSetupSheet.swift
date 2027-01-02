import SwiftUI
import GhosttyTerminal
import GrafttyProtocol

/// Shared first-checkout confirmation for Mac and mobile.
public struct RemoteProjectSetupSheet: View {
    public struct CopySource {
        public let name: String
        let repositoryID: String
        let open: OpenProjectSetupChannel

        public init(name: String, repositoryID: String, open: @escaping OpenProjectSetupChannel) {
            self.name = name
            self.repositoryID = repositoryID
            self.open = open
        }

        @MainActor func openConfiguration() async throws -> ProjectSetupSend {
            do { return try await open() }
            catch is CancellationError { throw CancellationError() }
            catch { throw ProjectSetupFailure(.transfer) }
        }
    }

    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif
    let host: String
    let project: String
    let originKey: String?
    let source: CopySource?
    let open: OpenProjectSetupChannel
    let initialMigrationWorktreePath: String?
    let didMove: ((String) -> Void)?
    let ready: (RemoteRepositoryInfo, Set<TeamHookRuntime>) -> Void
    @State private var origin: String
    @State private var copyHistory: Bool
    @State private var copyProviderConfiguration = true
    @State private var overwriteExistingSkills = false
    @State private var agents: Set<TeamHookRuntime> = []
    @State private var job: Task<Void, Never>?
    @State private var terminal: ProjectCloneTerminal?
    @State private var transferProgress: (sent: Int, total: Int)?
    @State private var migration: WorktreeMigrationSheet.Request?
    @State private var error: String?
    @State private var preparedOrigin: String?
    @State private var skippedSkills = SkippedSkillsNotice()
    @FocusState private var terminalFocused: Bool

    public init(host: String, project: String, originKey: String?, source: CopySource?,
                open: @escaping OpenProjectSetupChannel,
                initialMigrationWorktreePath: String? = nil,
                didMove: ((String) -> Void)? = nil,
                ready: @escaping (RemoteRepositoryInfo, Set<TeamHookRuntime>) -> Void) {
        self.host = host
        self.project = project
        self.originKey = originKey
        self.source = source
        self.open = open
        self.initialMigrationWorktreePath = initialMigrationWorktreePath
        self.didMove = didMove
        self.ready = ready
        _origin = State(initialValue: RemoteProjectSetup.suggestedOrigin(originKey))
        _copyHistory = State(initialValue: source != nil)
    }

    public var body: some View {
        VStack(spacing: 0) {
            #if os(iOS)
            if !skippedSkills.skills.isEmpty {
                skippedResult
            } else if terminal == nil {
                VStack(spacing: 0) {
                    ScrollView {
                        setupContent.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    }
                    Divider()
                    setupActions.fixedSize(horizontal: false, vertical: true).padding(20)
                }
            } else {
                setupForm
            }
            #else
            setupForm
            #if os(macOS)
                .frame(width: terminal == nil ? 460 : 620)
            #endif
            #endif
        }
        .sheet(item: $migration) { WorktreeMigrationSheet(request: $0) }
        .onDisappear { job?.cancel() }
        .interactiveDismissDisabled(job != nil)
    }

    private var setupForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            setupContent
            SkippedSkillsNoticeView(skippedSkills)
            setupActions
        }
        .padding(20)
    }

    private var setupContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set up \(project) on \(host)?").font(.headline)
            if terminal == nil {
                VStack(alignment: .leading, spacing: 10) {
                    if let source {
                        Picker("Source", selection: $copyHistory) {
                            Text("Copy from \(source.name)").tag(true)
                            Text("Clone from origin").tag(false)
                        }
                        .onChange(of: copyHistory) { terminal = nil; error = nil }
                    }
                    Text(copyHistory ? "Copy committed branches and tags, including unpushed commits. If the host already has this checkout, setup reuses it."
                         : "Git will clone on \(host). You can answer sign-in prompts in the terminal below.")
                    if copyHistory, let source, let originKey, let didMove {
                        Button("Move a worktree with its conversations…") {
                            migration = .init(host: host, source: source, origin: originKey, destination: .firstCheckout(setup),
                                initialWorktreePath: initialMigrationWorktreePath,
                                open: open, didMove: { path in dismiss(); didMove(path) })
                        }.disabled(setup.origin.isEmpty)
                    }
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
                    if !agents.isEmpty, let source {
                        Toggle("Use agent skills and plugins from " + source.name, isOn: $copyProviderConfiguration)
                        if copyProviderConfiguration {
                            Toggle("Overwrite changed skills on " + host, isOn: $overwriteExistingSkills)
                        }
                    }
                }.disabled(job != nil)
            }
            if let terminal {
                TerminalSurfaceView(context: terminal.view).terminalFocusOnAppear($terminalFocused)
                    .frame(minHeight: 150, idealHeight: 220)
                    .accessibilityIdentifier("project-setup-terminal")
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }
    }

    private var setupActions: some View {
        HStack {
            if job != nil {
                if preparedOrigin != nil {
                    ProgressView("Configuring checkout").controlSize(.small)
                } else if let progress = transferProgress, progress.sent < progress.total {
                    ProgressView(value: Double(progress.sent), total: Double(progress.total)) {
                        Text("Copying committed history")
                    }
                } else { ProgressView().controlSize(.small) }
            }
            Spacer()
            cancelButton
            if terminal != nil, job == nil {
                Button("Edit Setup") { terminal = nil; error = nil }
            }
            Button(preparedOrigin == setup.origin ? "Retry Configuration" : "Set Up Project") { job = Task { await submit() } }
                .keyboardShortcut(.defaultAction)
                .disabled(job != nil || setup.origin.isEmpty)
        }
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) { job?.cancel(); dismiss() }
            .keyboardShortcut(.cancelAction)
    }

    #if os(iOS)
    private var skippedResult: some View {
        let details = SkippedSkillsDetails(skills: skippedSkills.skills)
        let actionLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing))
            : AnyLayout(HStackLayout())
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    details.heading
                    details.rows
                    if let error = skippedSkills.overwriteError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .textSelection(.enabled)
                .accessibilityIdentifier("skipped-claude-skills")
            }
            Divider()
            actionLayout {
                cancelButton.buttonStyle(.bordered)
                if skippedSkills.canOverwrite {
                    Button("Overwrite Changed Skills") {
                        Task { await skippedSkills.overwrite() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(skippedSkills.isOverwriting)
                }
                Button("Continue", action: skippedSkills.dismiss)
                    .buttonStyle(.borderedProminent)
                    .disabled(skippedSkills.isOverwriting)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(20)
        }
    }
    #endif

    private var setup: RemoteProjectSetup {
        var setup = RemoteProjectSetup(origin: origin.trimmingCharacters(in: .whitespacesAndNewlines), agents: agents, expectedOriginKey: originKey)
        setup.copyClaudeProfile = source != nil && agents.contains(.claude) && copyProviderConfiguration
        setup.copyProviderPlugins = source != nil && copyProviderConfiguration
        setup.overwriteExistingSkills = source != nil && copyProviderConfiguration && overwriteExistingSkills
        return setup
    }

    @MainActor private func clone(_ setup: RemoteProjectSetup, send: @escaping ProjectSetupSend) async throws -> WorktreeManagementResponse {
        let start = try await send(.projectSetup(.clone(setup)))
        if case .error(let code, _, _, _) = start, ["malformed-request", "setup-unavailable"].contains(code) {
            // Older hosts can still perform their original noninteractive clone.
            let legacy = try await send(.setupProject(setup))
            if case .error(let code, let message, _, _) = legacy {
                throw ProjectSetupFailure.legacyClone(code: code, message: message)
            }
            return legacy
        }
        guard case .projectSetup(.started(let id)) = start else { return start }
        let display = ProjectCloneTerminal()
        terminal = display
        let result: WorktreeManagementResponse
        do {
            result = try await display.run(id: id) { try await send(.projectSetup($0)) }
        } catch {
            _ = try? await Task { try await send(.projectSetup(.close(id))) }.value
            throw error
        }
        _ = try? await send(.projectSetup(.close(id)))
        return result
    }

    /// Returns the Claude skills the source left out, for the caller to show before continuing.
    @MainActor public static func copyClaudeConfiguration(to repository: RemoteRepositoryInfo, from source: CopySource,
                                                    origin: String, destination: @escaping ProjectSetupSend) async throws -> [ClaudeProfileSkippedSkill] {
        guard let supported = repository.supportsRunnerClaudeProfile else {
            throw ProjectSetupFailure(.incompatible)
        }
        guard supported else { return [] }
        return try await RunnerClaudeSetup.copy(repositoryID: source.repositoryID, destinationID: repository.id,
            origin: origin, source: source.openConfiguration(), destination: destination)
    }

    @MainActor public static func configure(to repository: RemoteRepositoryInfo, from source: CopySource,
                                            origin: String, providers: Set<TeamHookRuntime>, copyClaude: Bool,
                                            overwriteExistingSkills: Bool = false,
                                            destination: @escaping ProjectSetupSend) async throws -> [ClaudeProfileSkippedSkill] {
        var skipped: [ClaudeProfileSkippedSkill] = []
        if repository.supportsRunnerEnvironment == true {
            let send = try await source.openConfiguration()
            let selected: [TeamHookRuntime?] = providers.isEmpty ? [nil] : TeamHookRuntime.allCases.filter(providers.contains)
            for provider in selected {
                skipped += try await RunnerClaudeSetup.copyEnvironment(repositoryID: source.repositoryID, destinationID: repository.id,
                    origin: origin, provider: provider, overwriteExistingSkills: overwriteExistingSkills,
                    source: send, destination: destination)
            }
        }
        if repository.supportsRunnerEnvironment != true, !providers.isEmpty {
            skipped.append(.init(name: "Provider plugins", reason: "Update the destination host to copy user skills and plugins."))
        }
        if copyClaude {
            let claudeIssues = try await copyClaudeConfiguration(to: repository, from: source, origin: origin, destination: destination)
            skipped += claudeIssues.filter { !skipped.contains($0) }
        }
        return skipped
    }

    @MainActor private func submit() async {
        error = nil
        terminal = nil
        preparedOrigin = nil
        defer { job = nil; transferProgress = nil }
        do {
            let setup = self.setup
            let send = try await open()
            let response: WorktreeManagementResponse
            if copyHistory, let source {
                response = try await ProjectHistoryCopy.run(repositoryID: source.repositoryID, sourceName: source.name, setup: setup,
                    openSource: source.open, destination: { try await send(.projectSetup($0)) },
                    progress: { transferProgress = ($0, $1) })
            } else {
                response = try await clone(setup, send: send)
            }
            try Task.checkCancellation()
            switch response {
            case .repositories(let repositories) where repositories.count == 1:
                preparedOrigin = setup.origin
                terminal = nil
                if let source, let originKey {
                    let configuredProviders: Set<TeamHookRuntime> = setup.copyProviderPlugins == true ? agents : []
                    let copyClaude = setup.copyClaudeProfile == true
                    let overwrite = setup.overwriteExistingSkills == true
                    let targetRepo = repositories[0]
                    let skipped = try await Self.configure(to: targetRepo, from: source, origin: originKey,
                        providers: configuredProviders, copyClaude: copyClaude, overwriteExistingSkills: overwrite, destination: send)
                    let onOverwrite: (@MainActor () async throws -> [ClaudeProfileSkippedSkill])?
                    if overwrite || configuredProviders.isEmpty {
                        onOverwrite = nil
                    } else {
                        onOverwrite = {
                            try await Self.configure(to: targetRepo, from: source, origin: originKey,
                                providers: configuredProviders, copyClaude: copyClaude, overwriteExistingSkills: true, destination: send)
                        }
                    }
                    await skippedSkills.acknowledge(skipped, onOverwrite: onOverwrite)
                    try Task.checkCancellation()
                }
                dismiss()
                ready(repositories[0], agents)
            case .error(let code, let message, _, _):
                error = ProjectSetupFailure.checkoutMessage(code: code, message: message)
            default: error = "The host did not return the prepared checkout."
            }
        } catch is CancellationError {
        } catch {
            if preparedOrigin != nil {
                self.error = ProjectSetupFailure.configurationMessage(error) + " Retry configuration to reuse the checkout."
            } else {
                self.error = (error as? ProjectSetupFailure)?.localizedDescription
                    ?? "Couldn’t prepare the checkout. Check the connection and retry setup."
            }
        }
    }
}
