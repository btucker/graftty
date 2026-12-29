import SwiftUI
import AppKit
import GrafttyKit
import GrafttyCommandUI

/// Settings pane for provider integration, team event routing, and the
/// per-event prompt.
struct AgentsSettingsPane: View {
    private enum ProviderRowState: Equatable {
        case checking
        case status(AgentPluginProviderStatus)
        case installing
    }

    @AppStorage private var defaultAgentProvider: String
    @AppStorage private var teamPrompt: String
    /// Mirrors `SettingsKeys.agentPluginInstalledRevision` so the missing-plugin
    /// warning updates as soon as an installation records its revision.
    @AppStorage private var installedPluginRevision: Int
    @AppStorage("teamEventRoutingPreferences") private var teamEventRoutingPreferences = TeamEventRoutingPreferences()
    private let defaults: UserDefaults
    @State private var providerStates: [AgentPluginProvider: ProviderRowState] = Dictionary(
        uniqueKeysWithValues: TeamHookRuntime.allCases.map { ($0, .checking) }
    )
    @State private var cloud: CloudPresentation?
    @State private var isRefreshingStatuses = false
    @State private var isInstallingBulk = false
    @State private var pluginSetupStatus: String?
    @State private var showingManualCommands = false
    @State private var manualCommands = ""
    @State private var manualCommandsError: String?
    @State private var copiedManualCommands = false
    private let automaticUpdate = AgentPluginAutomaticUpdate.shared

    private var isAnyProviderInstalling: Bool {
        isInstallingBulk || providerStates.values.contains(.installing)
    }

    private var pluginSetupIsBusy: Bool {
        isAnyProviderInstalling || automaticUpdate.isRunning
    }

    private var resolvedStatuses: [AgentPluginProvider: AgentPluginProviderStatus] {
        providerStates.compactMapValues { state in
            if case .status(let status) = state { return status }
            return nil
        }
    }

    private var availableProviders: [AgentPluginProvider] {
        Self.availableProviders(in: resolvedStatuses)
    }

    private var allAvailableInstalled: Bool {
        !availableProviders.isEmpty && availableProviders.allSatisfy { resolvedStatuses[$0] == .installed }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        AgentPreference.migrate(in: defaults)
        _defaultAgentProvider = AppStorage(wrappedValue: "", AgentPreference.key, store: defaults)
        _installedPluginRevision = AppStorage(
            wrappedValue: 0,
            SettingsKeys.agentPluginInstalledRevision,
            store: defaults
        )
        _teamPrompt = AppStorage(
            wrappedValue: DefaultPrompts.eventPrompt,
            SettingsKeys.teamPrompt,
            store: defaults
        )
    }

    var body: some View {
        Form {
            Section {
                Picker("Default agent", selection: $defaultAgentProvider) {
                    Text("Choose an agent…").tag("")
                    ForEach(TeamHookRuntime.allCases, id: \.rawValue) { provider in
                        Label { Text(provider.displayName) } icon: {
                            AgentProviderIcon(provider: provider.rawValue)
                        }.tag(provider.rawValue)
                    }
                }
                if AgentPreference.needsMigrationChoice(in: defaults) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Your previous startup command includes custom options. Choose a default agent; the original command is retained for reference.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SettingsCodeWell(padding: 8) {
                            Text(defaults.string(forKey: "defaultCommand") ?? "")
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("New agents")
            } footer: {
                Text("Used for new agents on this host unless you choose a provider when launching. Existing agents keep their provider.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Cloud connections") {
                CloudConnectionRows(worktree: nil) { cloud = $0 }
            }
            .sheet(item: $cloud) { CloudAgentSheet($0) }

            Section {
                if let pluginsWarning, !isRefreshingStatuses {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.callout)
                        Text(pluginsWarning)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(0.1))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.5)
                    )
                }

                ForEach(TeamHookRuntime.allCases, id: \.rawValue) { provider in
                    providerRow(for: provider)
                }

                HStack(spacing: 8) {
                    Button(allAvailableInstalled ? "Reinstall All" : "Install All") {
                        installAllAvailableProviders()
                    }
                    .disabled(pluginSetupIsBusy || isRefreshingStatuses || availableProviders.isEmpty)
                    Spacer()
                }

                if let status = pluginSetupStatus ?? automaticUpdate.status {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                DisclosureGroup("Manual setup commands", isExpanded: $showingManualCommands) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let manualCommandsError {
                            Text(manualCommandsError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                        } else if manualCommands.isEmpty {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Preparing commands…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            SettingsCodeWell(padding: 10) {
                                Text(manualCommands)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            HStack {
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(manualCommands, forType: .string)
                                    copiedManualCommands = true
                                } label: {
                                    Label(
                                        copiedManualCommands ? "Copied" : "Copy Commands",
                                        systemImage: copiedManualCommands ? "checkmark" : "doc.on.doc"
                                    )
                                    .contentTransition(.symbolEffect(.replace))
                                }
                                .controlSize(.small)
                                Spacer()
                            }
                        }
                    }
                    .padding(.top, 6)
                }
                .onChange(of: showingManualCommands) { _, isExpanded in
                    if isExpanded && manualCommands.isEmpty {
                        loadManualCommands()
                    }
                }
            } header: {
                HStack {
                    Text("Provider plugins")
                    Spacer()
                    Button {
                        Task { await refreshStatuses() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh plugin status")
                    .accessibilityLabel("Refresh plugin status")
                    .disabled(pluginSetupIsBusy || isRefreshingStatuses)
                }
            } footer: {
                Text("Plugins connect agents to Graftty's skills, Attention, and agent teams, and refresh automatically after app updates. Start new agent sessions after installing. Add `.graftty/GRAFTTY.md` to customize agents per repository.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                ChannelRoutingMatrixView(prefs: $teamEventRoutingPreferences)
                Text("Choose which agents receive each automated team event and how it is delivered. \"Worktree agent\" is the agent in the event's worktree; \"Other worktree agents\" are agents in every other linked worktree in the same repo. \"Wake\" delivers immediately (coalescing rapid system events); \"Quiet\" queues the event until the next wake or user turn.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    PromptSectionHeader(title: "Per-event prompt") {
                        DefaultPrompts.restoreEventPrompt(in: defaults) {
                            teamPrompt = $0
                        }
                    }
                    SettingsCodeWell(padding: 4) {
                        TextEditor(text: $teamPrompt)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 110)
                            .font(.system(.callout, design: .monospaced))
                    }
                }
                .padding(.vertical, 2)

                AgentVariablesDocs()
            } header: {
                Text("Team events")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Stencil template rendered freshly for each automated event delivered to each agent. The rendered text is prepended to the event the agent receives. Useful for event-aware reactions — branch on agent.this_worktree to react differently when the event is about the agent's own worktree.")
                    Text("Clearing the editor disables this prompt. Restore Graftty Default immediately reloads the built-in text and removes your saved override so future built-in updates apply.")
                    Text("Changes apply to automated events written after the change. Already-written inbox events keep their existing rendered prompt.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .settingsPaneSizing()
        // Launch-time plugin work changes what the providers report, so read
        // the statuses once it has finished.
        .task(id: automaticUpdate.isRunning) {
            guard !automaticUpdate.isRunning else { return }
            await refreshStatuses()
        }
    }

    @ViewBuilder
    private func providerRow(for provider: AgentPluginProvider) -> some View {
        let state = providerStates[provider] ?? .checking
        HStack(spacing: 10) {
            SettingsIconBadge {
                AgentProviderIcon(provider: provider.rawValue)
                    .frame(width: 18, height: 18)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.displayName)
                    .font(.body.weight(.medium))
                providerStatusLabel(for: provider, state: state)
            }
            Spacer(minLength: 8)
            switch state {
            case .checking, .installing:
                ProgressView()
                    .controlSize(.small)
            case .status(.cliNotFound):
                EmptyView()
            case .status(.installed):
                Button("Reinstall") { install(provider: provider) }
                    .controlSize(.small)
                    .disabled(pluginSetupIsBusy || isRefreshingStatuses)
            case .status(.notInstalled), .status(.disabled), .status(.error):
                Button("Install") { install(provider: provider) }
                    .controlSize(.small)
                    .disabled(pluginSetupIsBusy || isRefreshingStatuses)
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func providerStatusLabel(for provider: AgentPluginProvider, state: ProviderRowState) -> some View {
        switch state {
        case .checking:
            Text("Checking…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .installing:
            Text("Installing…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .status(.installed):
            SettingsStatusIndicator(color: .green, text: "Installed")
        case .status(.disabled):
            SettingsStatusIndicator(color: .orange, text: "Disabled in \(provider.displayName)")
        case .status(.notInstalled):
            SettingsStatusIndicator(color: .secondary, text: "Not installed")
        case .status(.cliNotFound):
            Text("`\(provider.executable)` CLI not found")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .status(.error(let message)):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
                .help(message)
        }
    }

    private var pluginsWarning: String? {
        Self.missingPluginsWarning(installedRevision: installedPluginRevision)
    }

    /// AGENT-6.46: shown until the current provider plugin integration is
    /// installed, because without the plugins agents have no Graftty hooks.
    static func missingPluginsWarning(installedRevision: Int?) -> String? {
        guard !AgentPluginInstallOfferPolicy.isCurrentIntegrationInstalled(
            installedRevision: installedRevision
        ) else { return nil }
        return "Codex and Claude agents won't be connected to Graftty until the provider plugins are installed. Install them below, then start new agent sessions."
    }

    static func missingPluginsWarning(in defaults: UserDefaults) -> String? {
        missingPluginsWarning(
            installedRevision: defaults.object(forKey: SettingsKeys.agentPluginInstalledRevision) as? Int
        )
    }

    /// AGENT-6.173: live Codex/Claude statuses satisfy the integration once at
    /// least one is installed and no available one remains uninstalled or errored.
    static func isIntegrationSatisfied(
        by statuses: [AgentPluginProvider: AgentPluginProviderStatus]
    ) -> Bool {
        let marketplace: [AgentPluginProvider] = [.codex, .claude]
        let hasInstalled = marketplace.contains { statuses[$0] == .installed }
        guard hasInstalled else { return false }
        return marketplace.allSatisfy { provider in
            switch statuses[provider] {
            case .installed, .disabled, .cliNotFound:
                return true
            case .notInstalled, .error, .none:
                return false
            }
        }
    }

    struct InstallCheckpoints: Equatable {
        var recordsIntegration: Bool
        var advancesIntegrationBuild: Bool
        var advancesAntigravityBuild: Bool
    }

    /// AGENT-6.178: a build checkpoint stops the next launch from refreshing
    /// that plugin, and a live status of installed says nothing about which
    /// build installed it. Advance a checkpoint only for plugins this
    /// installation installed, so one it failed on or skipped still refreshes.
    static func checkpoints(
        afterInstalling installed: Set<AgentPluginProvider>,
        statuses: [AgentPluginProvider: AgentPluginProviderStatus]
    ) -> InstallCheckpoints {
        let recordsIntegration = isIntegrationSatisfied(by: statuses)
        let marketplace: [AgentPluginProvider] = [.codex, .claude]
        return InstallCheckpoints(
            recordsIntegration: recordsIntegration,
            advancesIntegrationBuild: recordsIntegration && marketplace.allSatisfy {
                statuses[$0] != .installed || installed.contains($0)
            },
            advancesAntigravityBuild: installed.contains(.antigravity)
        )
    }

    /// AGENT-6.173: bulk install targets only providers whose CLI is available.
    static func availableProviders(
        in statuses: [AgentPluginProvider: AgentPluginProviderStatus]
    ) -> [AgentPluginProvider] {
        TeamHookRuntime.allCases.filter { provider in
            guard let status = statuses[provider] else { return false }
            return status != .cliNotFound
        }
    }

    private func makeInstaller() -> AgentPluginInstaller {
        AgentPluginInstaller(grafttyCLIPath: GrafttyApp.agentHookCLIPath())
    }

    private func refreshStatuses() async {
        guard !isRefreshingStatuses else { return }
        isRefreshingStatuses = true
        for provider in TeamHookRuntime.allCases where providerStates[provider] != .installing {
            providerStates[provider] = .checking
        }
        let installer = makeInstaller()
        let statuses = await installer.providerStatuses()
        for (provider, status) in statuses where providerStates[provider] != .installing {
            providerStates[provider] = .status(status)
        }
        isRefreshingStatuses = false
    }

    private func install(provider: AgentPluginProvider) {
        guard !pluginSetupIsBusy else { return }
        providerStates[provider] = .installing
        pluginSetupStatus = nil
        Task {
            let installer = makeInstaller()
            let report = await installer.install(provider: provider)
            let updatedStatus = await installer.providerStatus(for: provider)
            providerStates[provider] = .status(updatedStatus)
            if report.succeeded {
                recordCheckpoints(afterInstalling: [provider])
            }
            pluginSetupStatus = report.succeeded ? report.summary : Self.setupStatus(failures: [report.summary])
        }
    }

    private func installAllAvailableProviders() {
        let targets = availableProviders
        guard !pluginSetupIsBusy, !targets.isEmpty else { return }
        isInstallingBulk = true
        pluginSetupStatus = nil
        for provider in targets {
            providerStates[provider] = .installing
        }
        Task {
            defer { isInstallingBulk = false }
            let installer = makeInstaller()
            var failures: [String] = []
            var installed: Set<AgentPluginProvider> = []
            for provider in targets {
                let report = await installer.install(provider: provider)
                let updatedStatus = await installer.providerStatus(for: provider)
                providerStates[provider] = .status(updatedStatus)
                if report.succeeded {
                    installed.insert(provider)
                } else {
                    failures.append(report.summary)
                }
            }
            recordCheckpoints(afterInstalling: installed)
            if failures.isEmpty {
                pluginSetupStatus = "All available plugins installed. Start new agent sessions."
            } else {
                pluginSetupStatus = Self.setupStatus(failures: failures)
            }
        }
    }

    static func setupStatus(failures: [String]) -> String {
        (failures + ["Fix the problem and try again, or use the manual setup commands below."]).joined(separator: " ")
    }

    private func recordCheckpoints(afterInstalling installed: Set<AgentPluginProvider>) {
        let checkpoints = Self.checkpoints(afterInstalling: installed, statuses: resolvedStatuses)
        let buildVersion = AgentPluginInstallOfferPolicy.currentBuildVersion
        AgentPluginInstallOfferPolicy.recordInstalledFromSettings(installed, in: defaults)
        if checkpoints.recordsIntegration {
            AgentPluginInstallOfferPolicy.recordInstalled(
                in: defaults,
                buildVersion: checkpoints.advancesIntegrationBuild ? buildVersion : nil
            )
        }
        if checkpoints.advancesAntigravityBuild, let buildVersion, !buildVersion.isEmpty {
            defaults.set(buildVersion, forKey: SettingsKeys.antigravityPluginInstalledBuildVersion)
        }
    }

    private func loadManualCommands() {
        copiedManualCommands = false
        manualCommandsError = nil
        let installer = makeInstaller()
        Task {
            do {
                manualCommands = try await OffMainIO.run {
                    try installer.manualCommandsScript()
                }
            } catch {
                // The commands stay empty, so opening the section again retries.
                manualCommandsError = "Could not prepare manual commands: \(error)"
            }
        }
    }
}

private struct PromptSectionHeader: View {
    let title: String
    let restore: () -> Void

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Button("Restore Graftty Default", action: restore)
                .buttonStyle(.link)
                .controlSize(.small)
        }
    }
}

/// Disclosure list of the Stencil variables available to the per-event
/// prompt editor.
private struct AgentVariablesDocs: View {
    var body: some View {
        DisclosureGroup("Available variables in your template") {
            VStack(alignment: .leading, spacing: 6) {
                variableRow("agent.branch", "String — agent's branch.")
                variableRow("agent.main_worktree", "Bool — true if in the repo's main worktree.")
                variableRow("agent.this_worktree", "Bool — true if event is about agent's own worktree.")
                variableRow("agent.other_worktree", "Bool — true if event is about another worktree.")
                variableRow("event.type", "String — wire-format event type:")
                VStack(alignment: .leading, spacing: 3) {
                    wireTypeRow(TeamChannelEvents.WireType.prStateChanged, "PR opened/closed/draft/merged.")
                    wireTypeRow(TeamChannelEvents.WireType.ciConclusionChanged, "PR's CI conclusion changed.")
                    wireTypeRow(TeamChannelEvents.WireType.mergeStateChanged, "Branch mergeability vs. default branch changed.")
                    wireTypeRow(TeamChannelEvents.WireType.autoTrackFailed, "Auto-track pull or merge failed and handed off.")
                    wireTypeRow(TeamChannelEvents.WireType.worktreeAskPending, "Worktree has an unanswered ask past the debounce window.")
                    wireTypeRow(TeamChannelEvents.WireType.worktreeBlockerChanged, "Worktree blocker was added, cleared, or failed a check.")
                    wireTypeRow(TeamChannelEvents.WireType.agentLifecycle, "Managed agent completed, exited, failed, or closed.")
                    wireTypeRow(TeamChannelEvents.EventType.memberJoined, "New worktree joined the team.")
                    wireTypeRow(TeamChannelEvents.EventType.memberLeft, "Worktree left the team.")
                }
                .padding(.leading, 12)
                variableRow("body", "String — original event body.")
                variableRow("event.attrs", "Object — event attribute dictionary.")
                variableRow("event.body", "String — original event body.")
            }
            .padding(.top, 6)
        }
    }

    private func variableRow(_ name: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: name)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.primary)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func wireTypeRow(_ value: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "\"\(value)\"")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.primary)
            Text("— \(detail)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
