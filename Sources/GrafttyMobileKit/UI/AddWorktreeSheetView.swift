#if canImport(UIKit)
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient
import SwiftUI

/// @spec REMOTE-13.10: When GrafttyMobile creates a worktree, the Add Worktree sheet shall ask for the project first, then the destination host, loading that host's branches after any confirmed project setup.
public struct AddWorktreeSheetView: View {

    /// One checkout of the project, reached through the host that reported it.
    public struct Route: Identifiable {
        public let choice: AddWorktreeHostChoice
        public let host: Host
        public let provider: RemoteConnectionProvider
        public let repositoryID: String?
        public var id: String { choice.id }
        var isDirectCheckout: Bool { host.remoteDeviceID != nil && choice.path != nil && choice.path == repositoryID }
    }

    public struct Target: Identifiable {
        public let id: String
        public let name: String
        public let routes: [Route]
        public var originKey: String? = nil
    }

    public let targets: [Target]
    public let initialProjectID: String?
    public struct Submission {
        public let request: CreateWorktreeClient.Request
        public let repository: RemoteRepositoryInfo
        public let existingSource: RemoteRepositoryInfo.Branch.Source?
        public let route: Route
    }

    public let onSubmit: (Submission) -> Void
    private let onMigrated: ((Host, String) -> Void)?
    private let openSetup: (Route) async throws -> ProjectSetupSend
    private let send: (Route, WorktreeManagementRequest) async throws -> WorktreeManagementResponse

    @Environment(\.dismiss) private var dismiss
    @State private var selectedProjectID: String?
    @State private var migration: WorktreeMigrationSheet.Request?
    @State private var setupRoute: Route?
    @State private var prepared: (project: String, route: Route)?
    // A host refresh can temporarily remove a checkout. Keep its label for the
    // picker, but only load or submit through a route in the current list.
    @State private var selectedChoice: AddWorktreeHostChoice?
    @State private var loadGeneration = 0
    @State private var repositoryLoad: (id: LoadID, state: ReposState)?
    @State private var worktreeName: String = ""
    @State private var branchName: String = ""
    /// Once the user types a branch that differs from the worktree name,
    /// stop auto-syncing so their edit sticks.
    @State private var branchMirrorsWorktree: Bool = true
    @State private var branchMode: BranchMode = .newBranch
    @State private var isSubmitting: Bool = false
    @State private var promptPreparation = WorktreePromptPreparation()
    @State private var promptPasteTarget = WorktreePromptEditor.PasteTarget()
    @State private var submissionTask: Task<Void, Never>?
    @State private var profileSourceID: String?
    @State private var overwriteExistingSkills = false
    @State private var profileError: String?
    /// The host whose configuration is being copied before creation starts.
    @State private var copyingFrom: String?
    @State private var skippedSkills = SkippedSkillsNotice()
    @State private var agent = WorktreeAgentConfiguration()
    @State private var optionsExpanded: Bool = false
    @FocusState private var focusedField: Field?

    enum BranchMode { case newBranch, existing }
    private enum Field: Hashable { case worktreeName, branchName }

    public init(
        targets: [Target],
        initialProjectID: String?,
        onMigrated: ((Host, String) -> Void)? = nil,
        onSubmit: @escaping (Submission) -> Void
    ) {
        self.init(targets: targets, initialProjectID: initialProjectID, send: { route, request in
            try await RelayedWorktreeManagementClient.send(request, using: route.provider)
        }, openSetup: { route in
            guard let link = await route.provider() else { throw RelayedWorktreeManagementClient.ClientError.pairedConnectionUnavailable }
            return try await link.openProjectSetupChannel()
        }, onMigrated: onMigrated, onSubmit: onSubmit)
    }

    init(
        targets: [Target],
        initialProjectID: String?,
        send: @escaping (Route, WorktreeManagementRequest) async throws -> WorktreeManagementResponse,
        openSetup: ((Route) async throws -> ProjectSetupSend)? = nil,
        onMigrated: ((Host, String) -> Void)? = nil,
        onSubmit: @escaping (Submission) -> Void
    ) {
        self.targets = targets
        self.initialProjectID = initialProjectID
        self.send = send
        self.openSetup = openSetup ?? { route in { try await send(route, $0) } }
        self.onSubmit = onSubmit
        self.onMigrated = onMigrated
        _selectedProjectID = State(initialValue: initialProjectID ?? (targets.count == 1 ? targets[0].id : nil))
        _optionsExpanded = State(initialValue: WorktreeOptionsSummary.shouldAutoExpand(
            needsProjectOrHostSelection: initialProjectID == nil && targets.count > 1
        ))
    }

    private var target: Target? { targets.first { $0.id == selectedProjectID } }
    private var routes: [Route] {
        let routes = target?.routes ?? []
        guard let prepared, prepared.project == selectedProjectID else { return routes }
        // The first host snapshot containing the checkout may arrive before or after the setup reply.
        return routes.filter { $0.host.id != prepared.route.host.id ||
            ($0.choice.setupHost == nil && $0.repositoryID != prepared.route.repositoryID) } + [prepared.route]
    }
    private var selectedRoute: Route? {
        routes.first { $0.id == selectedChoice?.id && $0.choice.isSelectable && $0.choice.setupHost == nil }
    }

    /// Opening the sheet only dials a cached host when every host needs reconnection.
    private func chooseDefaultRoute() {
        let lastUsed = selectedProjectID.flatMap { UserDefaults.standard.string(forKey: "addWorktree.lastHost.\($0)") }
        selectedChoice = AddWorktreeHostChoice.defaultChoice(routes.map(\.choice), lastUsedID: lastUsed)?.choice
    }

    private func selectRoute(_ routeID: String?) {
        guard selectedChoice?.id != routeID, let route = routes.first(where: { $0.id == routeID }),
              route.choice.isSelectable else { return }
        focusedField = nil
        if route.choice.setupHost != nil {
            setupRoute = route
            return
        }
        selectedChoice = route.choice
        loadGeneration += 1
    }

    static func existingBranchSource(
        _ branchName: String,
        in repository: RemoteRepositoryInfo
    ) -> RemoteRepositoryInfo.Branch.Source {
        repository.branches.first(where: { $0.name == branchName })?.source ?? .automatic
    }

    private enum ReposState {
        case loading
        case loaded(RemoteRepositoryInfo)
        case empty
        case error(String)
        case noSelection
    }

    private struct LoadID: Equatable {
        let routeID: String
        let hostID: UUID
        let repositoryID: String?
        let generation: Int
    }

    private var loadID: LoadID? {
        selectedRoute.map {
            LoadID(routeID: $0.id, hostID: $0.host.id, repositoryID: $0.repositoryID, generation: loadGeneration)
        }
    }

    private var reposState: ReposState {
        guard let loadID else { return targets.isEmpty ? .empty : .noSelection }
        guard let repositoryLoad, repositoryLoad.id == loadID else { return .loading }
        return repositoryLoad.state
    }

    private var hasRepoError: Bool {
        if case .error = reposState { return true }
        return false
    }

    private var isRepoLoading: Bool {
        if case .loading = reposState { return true }
        return false
    }

    private var optionsSummary: String {
        let choices = AddWorktreeHostChoice.labeled(routes.map(\.choice))
        let showProject = initialProjectID == nil && targets.count > 1
        let projectLabel: String? = showProject ? (target?.name ?? "Choose project") : nil
        let showHost = AddWorktreeHostChoice.showsRow(choices) || (selectedChoice != nil && selectedRoute == nil)
        let hostLabel: String?
        if showHost {
            if let selectedChoice, !choices.contains(where: { $0.id == selectedChoice.id }) {
                hostLabel = "\(selectedChoice.host) · Unavailable"
            } else if let selectedChoice {
                hostLabel = choices.first(where: { $0.id == selectedChoice.id })?.label ?? selectedChoice.host
            } else {
                hostLabel = "Choose host"
            }
        } else {
            hostLabel = nil
        }
        return WorktreeOptionsSummary.text(
            project: projectLabel,
            host: hostLabel,
            worktreeName: worktreeName,
            branchMode: branchMode == .newBranch ? .newBranch : .existing,
            branchName: branchName
        )
    }

    public var body: some View {
        let route = selectedRoute
        let id = loadID
        return NavigationStack {
            Form {
                if case .empty = reposState {
                    ContentUnavailableView(
                        "No projects",
                        systemImage: "folder.badge.questionmark",
                        description: Text("Add a project on a paired host first.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    agentComposerSection
                    if case .error(let msg) = reposState {
                        ContentUnavailableView {
                            Label("Couldn't load repositories", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(msg)
                        } actions: {
                            Button("Retry") { loadGeneration += 1 }
                                .buttonStyle(.borderedProminent)
                        }
                        .listRowBackground(Color.clear)
                    }
                    worktreeOptionsSection
                }
            }
            .disabled(isSubmitting)
            // The notice waits while submitting, so it must sit outside the disabled form.
            .safeAreaInset(edge: .bottom) {
                if !skippedSkills.skills.isEmpty {
                    SkippedSkillsNoticeView(skippedSkills).padding().background(.bar)
                } else if let copyingFrom {
                    Label("Copying configuration from \(copyingFrom)…", systemImage: "arrow.down.doc")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(.bar)
                }
            }
            .navigationTitle("Add Worktree")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        submissionTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSubmitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Create") { submit() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSubmit)
                    }
                }
            }
            .onAppear {
                if selectedChoice == nil { chooseDefaultRoute() }
                if selectedRoute == nil && !targets.isEmpty {
                    optionsExpanded = true
                    promptPasteTarget.resignFocus()
                }
            }
            .onChange(of: selectedProjectID) { _, _ in chooseDefaultRoute() }
            .onChange(of: selectedChoice?.id) { _, _ in
                // Both choices name one destination. Carried to another, they would start a copy nobody asked for.
                profileSourceID = nil
                overwriteExistingSkills = false
            }
            .onChange(of: routes.map(\.choice)) { _, _ in
                if selectedChoice == nil { chooseDefaultRoute() }
                if selectedRoute == nil {
                    repositoryLoad = nil
                    if !targets.isEmpty { optionsExpanded = true }
                }
            }
            .onChange(of: profileSourceID) { _, _ in overwriteExistingSkills = false }
            .onChange(of: agent.provider) { _, _ in profileSourceID = nil }
            .onChange(of: agent.launchAgent) { _, launches in
                profileSourceID = nil
                if !launches {
                    optionsExpanded = true
                    promptPasteTarget.resignFocus()
                }
            }
            .onChange(of: hasRepoError) { _, hasError in
                if hasError {
                    optionsExpanded = true
                    promptPasteTarget.resignFocus()
                }
            }
            .onChange(of: profileError != nil) { _, hasError in
                if hasError {
                    optionsExpanded = true
                    promptPasteTarget.resignFocus()
                }
            }
            .task(id: id) {
                guard let route, let id, repositoryLoad?.id != id else { return }
                await loadRepos(for: route, id: id)
            }
            .sheet(item: $migration) { WorktreeMigrationSheet(request: $0) }
            .sheet(item: $setupRoute) { route in
                if let target, let hostID = route.choice.setupHost {
                    RemoteProjectSetupSheet(host: route.choice.host, project: target.name, originKey: target.originKey,
                        source: copySource(for: target), open: { try await openSetup(route) },
                        didMove: onMigrated.map { callback in { path in callback(route.host, path); dismiss() } },
                        ready: { repository, installed in
                            agent.selectInstalledAgent(installed)
                            let id = AddWorktreeHostChoice.checkoutID(hostID, repository.id)
                            let choice = AddWorktreeHostChoice(id: id, host: route.choice.host, path: repository.id, availability: .reachable)
                            prepared = (target.id, Route(choice: choice, host: route.host, provider: route.provider, repositoryID: repository.id))
                            selectedChoice = choice
                            loadGeneration += 1
                            if let loadID { repositoryLoad = (loadID, .loaded(repository)) }
                        })
                }
            }
            .onDisappear { submissionTask?.cancel(); promptPreparation.cancel() }
        }
    }

    private func copySource(for target: Target) -> RemoteProjectSetupSheet.CopySource? {
        guard target.originKey != nil, let source = Self.migrationSource(in: routes, selectedID: selectedChoice?.id),
              let repositoryID = source.repositoryID else { return nil }
        return .init(name: source.choice.host, repositoryID: repositoryID) {
            try await openSetup(source)
        }
    }

    static func migrationSource(in routes: [Route], selectedID: String?) -> Route? {
        let direct = routes.filter(\.isDirectCheckout)
        if let selectedID { return direct.first { $0.id == selectedID } }
        return direct.count == 1 ? direct.first : nil
    }

    static func migrationDestinations(in routes: [Route], from source: Route) -> [Route] {
        routes.filter { $0.isDirectCheckout && $0.host.remoteDeviceID != source.host.remoteDeviceID }
    }

    private var defaultProvider: TeamHookRuntime? {
        guard case .loaded(let repository) = reposState else { return nil }
        return repository.defaultAgentProvider
    }

    private var installedAgents: Set<String>? {
        guard case .loaded(let repository) = reposState else { return nil }
        return repository.installedAgents
    }

    private var modelLoader: AgentModelPicker.Loader {
        guard let route = selectedRoute, let repository = route.repositoryID else { return { _ in [] } }
        return AgentModelPicker.remote(target: repository) { request in try await send(route, request) }
    }

    @ViewBuilder
    private var agentComposerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                WorktreePromptImages(
                    images: $agent.promptImages,
                    files: $agent.promptFiles,
                    preparation: $promptPreparation,
                    pasteTarget: promptPasteTarget,
                    editorDisabled: !agent.launchAgent
                ) { attach in
                    WorktreePromptEditor(
                        text: $agent.taskDescription,
                        pasteTarget: promptPasteTarget,
                        autoFocus: agent.launchAgent && !optionsExpanded,
                        attach: attach
                    )
                    .overlay(alignment: .topLeading) {
                        if agent.taskDescription.isEmpty {
                            Text(agent.launchAgent ? "What do you want to do?" : "No agent message (shell only)")
                                .foregroundStyle(Color(uiColor: .placeholderText))
                                .padding(.top, 6)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                }
                Divider()
                WorktreeAgentPicker(agent: $agent, defaultProvider: defaultProvider, installed: installedAgents, loadModels: modelLoader)
                    .id(selectedRoute?.id)
            }
        } footer: {
            Text(agent.launchAgent
                 ? ProjectActionLabels.automaticWorktreeName
                 : "Opens a plain terminal without launching an agent.")
        }
    }

    @ViewBuilder
    private var worktreeOptionsSection: some View {
        Section {
            Button {
                let expanding = !optionsExpanded
                if expanding {
                    promptPasteTarget.resignFocus()
                } else {
                    focusedField = nil
                }
                withAnimation(.snappy(duration: 0.22)) {
                    optionsExpanded = expanding
                }
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Worktree options")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(optionsSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if isRepoLoading {
                        ProgressView().controlSize(.small)
                    }
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(optionsExpanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Worktree options")
            .accessibilityValue(optionsSummary)

            if optionsExpanded {
                projectAndHostRows
                draftRows
                runnerConfigurationRows
            }
        }
    }

    @ViewBuilder
    private var projectAndHostRows: some View {
        let choices = AddWorktreeHostChoice.labeled(routes.map(\.choice))
        if initialProjectID == nil, targets.count > 1 {
            Picker("Project", selection: $selectedProjectID) {
                Text("Select a project").tag(String?.none)
                ForEach(targets) { target in Text(target.name).tag(Optional(target.id)) }
            }
            .pickerStyle(.menu)
        }
        if AddWorktreeHostChoice.showsRow(choices) || (selectedChoice != nil && selectedRoute == nil) {
            Picker("Host", selection: Binding(get: { selectedChoice?.id }, set: selectRoute)) {
                if let selectedChoice, !choices.contains(where: { $0.id == selectedChoice.id }) {
                    Text("\(selectedChoice.host) · Unavailable").tag(Optional(selectedChoice.id)).selectionDisabled(true)
                } else if selectedChoice == nil {
                    Text("Choose a host").tag(String?.none)
                }
                ForEach(choices) { choice in
                    Text(choice.isSelectable ? choice.label : "\(choice.label) · Unavailable")
                        .tag(Optional(choice.id)).selectionDisabled(!choice.isSelectable)
                }
            }
            .pickerStyle(.menu)
            if let onMigrated, let target, let origin = target.originKey, let source = selectedRoute, let copy = copySource(for: target) {
                let destinations = Self.migrationDestinations(in: routes, from: source)
                if !destinations.isEmpty {
                    Menu("Move a worktree with its conversations…") {
                        ForEach(destinations) { route in
                            let label = choices.first { $0.id == route.id }?.label ?? route.choice.host
                            Button(label) {
                                guard let destinationID = route.repositoryID else { return }
                                migration = .init(host: label, source: copy, origin: origin, destination: .checkout(destinationID),
                                    open: { try await openSetup(route) }, didMove: { onMigrated(route.host, $0); dismiss() })
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var draftRows: some View {
        HStack(spacing: 12) {
            Text("Name")
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)
            nameField("Automatic if blank", text: $worktreeName, field: .worktreeName)
                .onChange(of: worktreeName) { _, new in
                    let sanitized = WorktreeNameSanitizer.sanitize(new)
                    if sanitized != new {
                        worktreeName = sanitized
                        return
                    }
                    if branchMode == .newBranch && branchMirrorsWorktree && branchName != sanitized {
                        branchName = sanitized
                    }
                }
        }
        Picker("Mode", selection: $branchMode) {
            Text("New branch").tag(BranchMode.newBranch)
            Text("Existing branch").tag(BranchMode.existing)
        }
        .pickerStyle(.segmented)

        if branchMode == .newBranch {
            nameField("feature-xyz", text: $branchName, field: .branchName)
                .onChange(of: branchName) { _, new in
                    let sanitized = WorktreeNameSanitizer.sanitize(new)
                    if sanitized != new {
                        branchName = sanitized
                        return
                    }
                    if sanitized != worktreeName {
                        branchMirrorsWorktree = false
                    }
                }
        } else {
            nameField("existing-branch-name", text: $branchName, field: .branchName)
                .onChange(of: branchName) { _, new in
                    let sanitized = WorktreeNameSanitizer.sanitize(new)
                    if sanitized != new {
                        branchName = sanitized
                    }
                }
        }
    }

    @ViewBuilder
    private var runnerConfigurationRows: some View {
        if let route = selectedRoute, case .loaded(let repo) = reposState,
           repo.supportsRunnerEnvironment == true || (agent.launchAgent && agent.provider == "claude" && repo.supportsRunnerClaudeProfile == true),
           !profileSources(for: route).isEmpty {
            Picker("Configuration source", selection: Binding(
                get: { chosenProfileSource(for: route)?.id ?? "" }, set: { profileSourceID = $0 })) {
                Text(repo.supportsRunnerClaudeProfile == true ? "Use saved runner configuration" : "Don't copy").tag("")
                ForEach(profileSources(for: route)) { Text($0.choice.host).tag($0.id) }
            }
            if repo.supportsRunnerEnvironment == true, chosenProfileSource(for: route) != nil {
                Text("Also updates the Git author for this repository and its worktrees.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Overwrite changed skills on " + route.choice.host, isOn: $overwriteExistingSkills)
            }
        }
        if let profileError { Text(profileError).foregroundStyle(.red) }
    }

    private func nameField(_ prompt: String, text: Binding<String>, field: Field) -> some View {
        TextField(prompt, text: text)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .focused($focusedField, equals: field)
            .submitLabel(.done)
            .onSubmit { focusedField = nil }
    }

    private var canSubmit: Bool {
        guard !isSubmitting, !promptPreparation.isLoading, case .loaded = reposState else { return false }
        return WorktreeNameSuggestion.canSubmit(
            worktreeName: worktreeName, branchName: branchName, existing: branchMode == .existing
        )
    }

    private func loadRepos(for route: Route, id: LoadID) async {
        guard !Task.isCancelled, id == loadID else { return }
        let state: ReposState
        do {
            switch try await send(route, .listRepositories) {
            case .repositories(let repos):
                if let repository = repos.first(where: { $0.id == route.repositoryID }) {
                    state = .loaded(repository)
                } else if repos.isEmpty {
                    state = .empty
                } else {
                    state = .error("\(route.choice.host) no longer tracks this repository.")
                }
            default: state = .error("The paired host returned an unexpected response.")
            }
        } catch {
            state = .error("Couldn't reach \(route.choice.host).")
        }
        guard !Task.isCancelled, id == loadID else { return }
        repositoryLoad = (id, state)
    }

    private func profileSources(for route: Route) -> [Route] {
        routes.filter { $0.isDirectCheckout && $0.host.remoteDeviceID != route.host.remoteDeviceID }
    }

    private func chosenProfileSource(for route: Route) -> Route? {
        guard let profileSourceID else { return nil }
        return profileSources(for: route).first { $0.id == profileSourceID }
    }

    private func submit() {
        guard canSubmit, let route = selectedRoute, case .loaded(let repository) = reposState else { return }
        profileError = nil
        isSubmitting = true
        var configuration = agent
        let existing = branchMode == .existing
        let name = worktreeName
        let branch = branchName
        let projectID = selectedProjectID
        submissionTask = Task { @MainActor in
            defer { isSubmitting = false; copyingFrom = nil }
            do {
                let names = try await WorktreeNameSuggestion.resolve(
                    worktreeName: name, branchName: branch, existing: existing,
                    repositoryName: repository.displayName, taskDescription: configuration.taskDescription,
                    reservedNames: Set(repository.branches.map(\.name)).union(repository.reservedWorktreeNames ?? [])
                )
                try Task.checkCancellation()
                if repository.supportsRunnerEnvironment == true || (configuration.launchAgent && configuration.provider == "claude" && repository.supportsRunnerClaudeProfile == true),
                   let parent = chosenProfileSource(for: route), let id = parent.repositoryID, let origin = target?.originKey {
                    let source = RemoteProjectSetupSheet.CopySource(name: parent.choice.host, repositoryID: id) { try await openSetup(parent) }
                    let provider = configuration.launchAgent ? (configuration.provider.flatMap(TeamHookRuntime.init(rawValue:)) ?? repository.defaultAgentProvider) : nil
                    let providers: Set<TeamHookRuntime> = provider.map { [$0] } ?? []
                    let overwrite = repository.supportsRunnerEnvironment == true && overwriteExistingSkills
                    copyingFrom = parent.choice.host
                    let skipped = try await RemoteProjectSetupSheet.configure(
                        to: repository, from: source, origin: origin, providers: providers,
                        copyClaude: provider == .claude, overwriteExistingSkills: overwrite, destination: openSetup(route))
                    copyingFrom = nil
                    let onOverwrite: (@MainActor () async throws -> [ClaudeProfileSkippedSkill])?
                    if overwrite || providers.isEmpty || repository.supportsRunnerEnvironment != true {
                        onOverwrite = nil
                    } else {
                        onOverwrite = {
                            try await RemoteProjectSetupSheet.configure(
                                to: repository, from: source, origin: origin, providers: providers,
                                copyClaude: provider == .claude, overwriteExistingSkills: true, destination: openSetup(route))
                        }
                    }
                    await skippedSkills.acknowledge(skipped, onOverwrite: onOverwrite)
                    try Task.checkCancellation()
                }
                configuration.automaticWorktreeName = names.automatic
                let request = CreateWorktreeClient.Request(
                    repoPath: repository.id, worktreeName: names.worktree, branchName: names.branch,
                    existing: existing, agent: configuration
                )
                if let projectID {
                    UserDefaults.standard.set(route.id, forKey: "addWorktree.lastHost.\(projectID)")
                }
                onSubmit(Submission(
                    request: request, repository: repository,
                    existingSource: existing
                        ? Self.existingBranchSource(names.branch, in: repository)
                        : nil,
                    route: route
                ))
                dismiss()
            } catch is CancellationError {
            } catch {
                profileError = error.localizedDescription
            }
        }
    }
}
#endif
