import SwiftUI
import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol

/// Sheet for creating a new worktree under a repo. Collects a directory
/// name (used for the worktree path at `<repo>/.worktrees/<name>`) and a
/// branch selection: either a fresh branch name (mirrors the worktree
/// name until edited independently) or an existing branch picked from
/// `BranchPicker`. State lives in `AddWorktreeFormController` so each
/// mode's input survives mode toggles (`GIT-5.19`).
struct AddWorktreeSheet: View {
    typealias BranchMode = AddWorktreeFormController.BranchMode

    let repoDisplayName: String
    let initialWorktreeName: String
    let branchEntries: [BranchPickerEntry]
    let reservedWorktreeNames: [String]
    let namingRepository: String
    let defaultBranchStatus: WebServer.RepoInfo.DefaultBranchStatus?
    let onPullDefaultBranch: () async -> String?
    let onSubmit: (String, BranchSelection, WorktreeAgentConfiguration) async -> String?
    let onCancel: () -> Void
    let hostContext: AddWorktreeHostContext?
    let defaultProvider: TeamHookRuntime?
    let installedAgents: Set<String>?
    let loadModels: AgentModelPicker.Loader

    @State private var copyingFrom: String?
    @State private var skippedSkills = SkippedSkillsNotice()
    @State private var migration: WorktreeMigrationSheet.Request?
    @State private var setupChoice: AddWorktreeHostChoice?
    @State private var controller: AddWorktreeFormController
    @State private var isSubmitting: Bool = false
    @State private var promptPreparation = WorktreePromptPreparation()
    @State private var isPullingDefaultBranch: Bool = false
    @State private var defaultBranchOfferDismissed: Bool = false
    @State private var errorMessage: String?
    @State private var submissionTask: Task<Void, Never>?
    @State private var optionsExpanded: Bool
    @State private var sheetWindow = WeakWindow()
    @State private var formHeight: CGFloat = 0
    @State private var heightLimit: CGFloat?

    @FocusState private var worktreeFieldFocused: Bool
    @State private var taskFieldFocused = false

    init(
        repoDisplayName: String,
        initialWorktreeName: String = "",
        branchEntries: [BranchPickerEntry] = [],
        reservedWorktreeNames: [String] = [],
        namingRepository: String? = nil,
        defaultBranchStatus: WebServer.RepoInfo.DefaultBranchStatus? = nil,
        onPullDefaultBranch: @escaping () async -> String? = { nil },
        onSubmit: @escaping (String, BranchSelection, WorktreeAgentConfiguration) async -> String?,
        onCancel: @escaping () -> Void,
        draft: AddWorktreeFormController? = nil,
        hostContext: AddWorktreeHostContext? = nil,
        defaultProvider: TeamHookRuntime? = nil,
        installedAgents: Set<String>? = nil,
        loadModels: @escaping AgentModelPicker.Loader = { _ in [] }
    ) {
        self.repoDisplayName = repoDisplayName
        self.initialWorktreeName = initialWorktreeName
        self.branchEntries = branchEntries
        self.reservedWorktreeNames = reservedWorktreeNames
        self.namingRepository = namingRepository ?? repoDisplayName
        self.defaultBranchStatus = defaultBranchStatus
        self.onPullDefaultBranch = onPullDefaultBranch
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        self.hostContext = hostContext
        self.defaultProvider = defaultProvider
        self.installedAgents = installedAgents
        self.loadModels = loadModels
        let controller = AddWorktreeFormController(initialWorktreeName: initialWorktreeName)
        if let draft {
            controller.worktreeName = draft.worktreeName
            controller.newBranchName = draft.newBranchName
            controller.worktreeMirrorsBranch = draft.worktreeMirrorsBranch
            controller.branchMirrorsWorktree = draft.branchMirrorsWorktree
            controller.agent = draft.agent
            if draft.branchMode == .existing { controller.carry(existingBranch: draft.existingSelection?.name, entries: branchEntries) }
        }
        _controller = State(initialValue: controller)
        let hasBranchWarning = controller.branchMode == .newBranch && (defaultBranchStatus?.behindCount ?? 0) > 0
        _optionsExpanded = State(initialValue: WorktreeOptionsSummary.shouldAutoExpand(
            launchAgent: controller.agent.launchAgent,
            needsProjectOrHostSelection: hostContext?.selectedID == "",
            hasHostError: hostContext?.loadError != nil,
            hasBranchWarning: hasBranchWarning,
            hasInitialWorktreeName: !initialWorktreeName.isEmpty
        ))
    }

    /// Another host's branches are loading. Input waits too, since that
    /// host's sheet replaces this one with what was entered when it was chosen.
    private var isLoadingHost: Bool { hostContext?.loadingID != nil }

    private var optionsSummary: String {
        let hostLabel: String?
        if let hostContext {
            hostLabel = hostContext.choices.first(where: { $0.id == hostContext.selectedID })?.label ?? "Choose host"
        } else {
            hostLabel = nil
        }
        let branchName = controller.branchMode == .newBranch
            ? controller.newBranchName
            : (controller.existingSelection?.name ?? "")
        return WorktreeOptionsSummary.text(
            host: hostLabel,
            worktreeName: controller.worktreeName,
            branchMode: controller.branchMode == .newBranch ? .newBranch : .existing,
            branchName: branchName
        )
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Worktree to \(hostContext?.projectName ?? repoDisplayName)")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                WorktreePromptImages(
                    images: $controller.agent.promptImages,
                    files: $controller.agent.promptFiles,
                    preparation: $promptPreparation,
                    editorDisabled: isSubmitting || isLoadingHost || !controller.agent.launchAgent
                ) {
                    WorktreePromptTextView(text: $controller.agent.taskDescription, focus: $taskFieldFocused)
                        .frame(height: 96)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .overlay(alignment: .topLeading) {
                            if controller.agent.taskDescription.isEmpty {
                                Text(controller.agent.launchAgent ? "What do you want to do?" : "No agent message (shell only)")
                                    .font(.body)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 2)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                } trailing: {
                    WorktreeAgentPicker(agent: $controller.agent, defaultProvider: defaultProvider,
                                        installed: installedAgents, loadModels: loadModels)
                        .disabled(isSubmitting || isLoadingHost)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                )

                Text(controller.agent.launchAgent
                     ? ProjectActionLabels.automaticWorktreeName
                     : "Opens a plain terminal without launching an agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        optionsExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: optionsExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                        Text("Worktree options")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        if isLoadingHost {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel("Loading branches")
                        }
                        Text(optionsSummary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Worktree options")
                .accessibilityValue(optionsSummary)

                if optionsExpanded {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        worktreeOptionsGrid
                        runnerConfigurationControls
                        if let context = hostContext, let source = context.copySource, let origin = context.originKey, !context.migrationTargets.isEmpty {
                            Menu("Move a worktree with its conversations…") {
                                ForEach(context.migrationTargets) { target in
                                    Button(target.label) {
                                        migration = .init(host: target.label, source: source, origin: origin, destination: .checkout(target.repository),
                                            open: { try await context.openSetup(target.host) }, didMove: { context.onMigrated(target.host, $0) })
                                    }
                                }
                            }
                        }
                    }
                    .padding(12)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )

            if shouldOfferDefaultBranchPull, let status = defaultBranchStatus {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(status.branchName) is \(status.behindCount) \(status.behindCount == 1 ? "commit" : "commits") behind \(status.remoteRef).")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Pull First") {
                            Task { await pullDefaultBranch() }
                        }
                        .disabled(isPullingDefaultBranch || isSubmitting || isLoadingHost)
                        Button("Create Anyway") {
                            defaultBranchOfferDismissed = true
                            startSubmission()
                        }
                        .disabled(isPullingDefaultBranch || isSubmitting || promptPreparation.isLoading || !controller.canSubmit
                                  || isLoadingHost)
                    }
                }
                .padding(10)
                .background(Color.yellow.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            if let copyingFrom {
                Label("Copying configuration from \(copyingFrom)…", systemImage: "arrow.down.doc")
            }
            SkippedSkillsNoticeView(skippedSkills)

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if controller.agent.launchAgent && taskFieldFocused {
                    Text("⌘↩ to create")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button("Cancel", role: .cancel) {
                    submissionTask?.cancel()
                    onCancel()
                }
                    .keyboardShortcut(.cancelAction)
                Button {
                    startSubmission()
                } label: {
                    if isSubmitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Create")
                    }
                }
                .keyboardShortcut(.return, modifiers: taskFieldFocused ? .command : [])
                .disabled(hostContext?.selectedID == "" || !controller.canSubmit || isSubmitting || promptPreparation.isLoading
                          || isPullingDefaultBranch || shouldOfferDefaultBranchPull || isLoadingHost)
            }
        }
        .padding(20)
    }

    var body: some View {
        ScrollView {
            form
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    formHeight = height
                    fitSheet()
                }
        }
        .frame(width: 460)
        .frame(maxHeight: heightLimit)
        .fixedSize(horizontal: false, vertical: true)
        .background(HostWindowReader { window in
            sheetWindow.window = window
            heightLimit = window?.screen.map { $0.visibleFrame.height * 0.9 }
            fitSheet()
        })
        .sheet(item: $migration) { WorktreeMigrationSheet(request: $0) }
        .sheet(item: $setupChoice) { choice in
            if let hostID = choice.setupHost, let hostContext {
                RemoteProjectSetupSheet(host: choice.host, project: hostContext.projectName,
                    originKey: hostContext.originKey, source: hostContext.copySource, open: { try await hostContext.openSetup(hostID) },
                    didMove: { hostContext.onMigrated(hostID, $0) },
                    ready: { repository, installed in
                        controller.agent.selectInstalledAgent(installed)
                        hostContext.onSetup(hostID, repository, controller)
                    })
            }
        }
        .onChange(of: controller.agent.launchAgent) { _, launches in
            if !launches {
                optionsExpanded = true
                worktreeFieldFocused = true
            } else {
                taskFieldFocused = true
            }
        }
        .onChange(of: hostContext?.loadError) { _, error in
            if error != nil { optionsExpanded = true }
        }
        .onChange(of: shouldOfferDefaultBranchPull) { _, behind in
            if behind { optionsExpanded = true }
        }
        .onDisappear { submissionTask?.cancel(); promptPreparation.cancel() }
        .onAppear {
            if !initialWorktreeName.isEmpty {
                optionsExpanded = true
                worktreeFieldFocused = true
                DispatchQueue.main.async {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }
            } else if controller.agent.launchAgent && !optionsExpanded {
                taskFieldFocused = true
            } else {
                worktreeFieldFocused = true
            }
        }
    }

    // A fitted sheet can keep its opening height after the form changes.
    // The first measurement and the window attachment can arrive in either order.
    private func fitSheet() {
        guard let window = sheetWindow.window, window.sheetParent != nil, formHeight > 0 else { return }
        let height = min(formHeight, heightLimit ?? formHeight)
        guard abs(window.contentLayoutRect.height - height) > 0.5 else { return }
        window.setContentSize(CGSize(width: window.contentLayoutRect.width, height: height))
    }

    @ViewBuilder
    private var worktreeOptionsGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
            if let hostContext {
                GridRow {
                    Text("Host:")
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                    Picker("Host", selection: Binding(
                        get: { hostContext.loadingID ?? hostContext.selectedID },
                        set: { id in
                            guard id != hostContext.selectedID else { return }
                            if let choice = hostContext.choices.first(where: { $0.id == id }), choice.setupHost != nil {
                                setupChoice = choice
                                return
                            }
                            hostContext.onSelect(id, controller)
                        }
                    )) {
                        if hostContext.selectedID.isEmpty { Text("Choose a host").tag("") }
                        ForEach(hostContext.choices) { choice in
                            Text(choice.label).tag(choice.id).selectionDisabled(!choice.isSelectable)
                        }
                    }
                    .labelsHidden()
                    .disabled(isSubmitting || promptPreparation.isLoading || isLoadingHost)
                    if isLoadingHost {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Loading branches")
                    }
                    }
                }
                if let loadError = hostContext.loadError {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Text(loadError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            GridRow {
                Text("Worktree name:")
                    .foregroundStyle(.secondary)
                TextField("Automatic if blank", text: $controller.worktreeName)
                    .textFieldStyle(.roundedBorder)
                    .focused($worktreeFieldFocused)
                    .onChange(of: controller.worktreeName) { _, new in
                        let sanitized = WorktreeNameSanitizer.sanitize(new)
                        if sanitized != new {
                            controller.worktreeName = sanitized
                            return
                        }
                        if controller.branchMode == .newBranch && controller.branchMirrorsWorktree {
                            controller.newBranchName = sanitized
                        }
                        if controller.branchMode == .existing,
                           let selName = controller.existingSelection?.name,
                           sanitized != selName {
                            controller.worktreeMirrorsBranch = false
                        }
                    }
            }
            GridRow {
                Text("Branch:")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Picker("", selection: $controller.branchMode) {
                        Text("New branch").tag(BranchMode.newBranch)
                        Text("Existing branch").tag(BranchMode.existing)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if controller.branchMode == .newBranch {
                        TextField("feature-xyz", text: $controller.newBranchName)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: controller.newBranchName) { _, new in
                                let sanitized = WorktreeNameSanitizer.sanitize(new)
                                if sanitized != new {
                                    controller.newBranchName = sanitized
                                    return
                                }
                                if sanitized != controller.worktreeName {
                                    controller.branchMirrorsWorktree = false
                                }
                            }
                    } else {
                        BranchPicker(
                            entries: branchEntries,
                            selection: Binding(
                                get: { controller.existingSelection },
                                set: { new in
                                    if let new {
                                        controller.pickExistingBranch(new)
                                    } else {
                                        controller.existingSelection = nil
                                    }
                                }
                            ),
                            onCommit: { startSubmission() }
                        )
                    }
                }
            }
        }
        .disabled(isSubmitting || isLoadingHost)
    }

    @ViewBuilder
    private var runnerConfigurationControls: some View {
        if controller.agent.launchAgent, let source = hostContext?.runnerConfigurationSource,
           let provider = controller.agent.provider.flatMap(TeamHookRuntime.init(rawValue:)) ?? source.defaultProvider,
           source.supportsPlugins || provider == .claude {
            let items = provider == .claude ? "configuration" : "skills and plugins"
            Toggle("Copy " + provider.displayName + " " + items + " from " + source.name, isOn: $controller.copyRunnerConfiguration)
                .disabled(isSubmitting)
            if controller.copyRunnerConfiguration && source.supportsPlugins {
                Text("Also updates the Git author for this repository and its worktrees.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Overwrite changed skills on runner", isOn: $controller.overwriteExistingSkills).disabled(isSubmitting)
            }
        }
    }

    private func startSubmission() {
        guard hostContext?.selectedID != "", controller.canSubmit, !isSubmitting, !promptPreparation.isLoading, !isLoadingHost,
              !isPullingDefaultBranch, !shouldOfferDefaultBranchPull else { return }
        errorMessage = nil
        isSubmitting = true
        submissionTask = Task { @MainActor in
            defer { isSubmitting = false; copyingFrom = nil }
            do {
                guard let submission = try await controller.submission(
                    repositoryName: namingRepository, branchEntries: branchEntries, reservedWorktreeNames: reservedWorktreeNames
                ) else { return }
                try Task.checkCancellation()
                if let source = hostContext?.runnerConfigurationSource,
                   let selectedProvider = controller.providerToCopy(defaultProvider: source.defaultProvider, supportsPlugins: source.supportsPlugins) {
                    let overwrite = source.supportsPlugins && controller.overwriteExistingSkills
                    copyingFrom = source.name
                    let skipped = try await source.copy(selectedProvider, overwrite)
                    copyingFrom = nil
                    let onOverwrite: (@MainActor () async throws -> [ClaudeProfileSkippedSkill])?
                    if overwrite || !source.supportsPlugins {
                        onOverwrite = nil
                    } else {
                        onOverwrite = { try await source.copy(selectedProvider, true) }
                    }
                    await skippedSkills.acknowledge(skipped, onOverwrite: onOverwrite)
                    try Task.checkCancellation()
                }
                if let err = await onSubmit(submission.worktree, submission.branch, submission.agent) {
                    errorMessage = err
                }
            } catch is CancellationError {
                // Closing the sheet during generation must not create a worktree.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private var shouldOfferDefaultBranchPull: Bool {
        guard controller.branchMode == .newBranch,
              let defaultBranchStatus,
              defaultBranchStatus.behindCount > 0,
              !defaultBranchOfferDismissed else {
            return false
        }
        return true
    }

    private func pullDefaultBranch() async {
        errorMessage = nil
        isPullingDefaultBranch = true
        defer { isPullingDefaultBranch = false }
        if let err = await onPullDefaultBranch() {
            errorMessage = err
        } else {
            defaultBranchOfferDismissed = true
        }
    }
}
