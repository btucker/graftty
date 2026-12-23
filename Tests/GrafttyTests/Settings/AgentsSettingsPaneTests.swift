import Testing
import SwiftUI
import GrafttyKit
@testable import Graftty

@Suite("AgentsSettingsPane Tests")
struct AgentsSettingsPaneTests {

    @Test("""
    @spec TEAM-1.6: The Agents Settings pane shall expose one user-editable Stencil-templated text area, `teamPrompt`, backed by `@AppStorage` and registered into `UserDefaults.standard` at app startup so non-binding readers see the same default until the user overrides it. Clearing the field to the empty string disables that prompt. It shall retain a non-empty compact automated-event default that renders the event body first, adds only event-specific actionable guidance, and omits generic delivery and same-worktree preambles; it shall render per recipient against the four event-scoped `agent` fields plus top-level `body` and `event` (`event.type`, `event.attrs`, `event.body`). Authored `team_message` rows bypass this event template and store no `agent_prompt`; automated events store rendered `agent_prompt` separately from their unchanged `body`. If an event template omits `{{ body }}`, the renderer appends it before rendering so older templates continue to surface event content. Hook delivery emits authored messages from raw `body`, automated events from `agent_prompt` when present, and otherwise falls through to `body`. Agents are customized per repository and worktree through `GRAFTTY.md` instruction files rather than a session prompt setting.
    """)
    func eventPromptIsTheOnlyEditablePrompt() {
        #expect(!DefaultPrompts.eventPrompt.isEmpty)
        #expect(DefaultPrompts.registrations.keys.sorted() == [SettingsKeys.teamPrompt])
    }

    @Test func eventPromptIsCompactAndUsesEventContext() {
        let p = DefaultPrompts.eventPrompt
        #expect(p.contains("{{ body }}"))
        #expect(p.contains("event.type"))
        #expect(!p.contains("automated team event"))
        #expect(!p.lowercased().contains("this event is about"))
    }

    /// Catches Stencil syntax errors in the per-event prompt across event
    /// agent shapes.
    @Test func defaultPromptsRenderUnderEveryAgentContext() {
        let shapes: [(isMainWorktree: Bool, thisWorktree: Bool, otherWorktree: Bool)] = [
            (true,  false, false),
            (false, true,  false),
            (false, false, true ),
            (false, false, false),
        ]
        for s in shapes {
            let ctx = EventBodyRenderer.makeAgentContext(
                branch: "b",
                isMainWorktree: s.isMainWorktree,
                thisWorktree: s.thisWorktree,
                otherWorktree: s.otherWorktree
            )
            #expect(EventBodyRenderer.renderAgentTemplate(
                DefaultPrompts.eventPrompt,
                agent: ctx,
                body: "PR #42 CI: pending → failure",
                event: [
                    "type": "ci_conclusion_changed",
                    "attrs": ["from": "pending", "to": "failure"],
                    "body": "PR #42 CI: pending → failure",
                ]
            ) != nil)
        }
    }

    /// The default per-event template uses a chained `{% if event.type == "…" %}`
    /// (Stencil has no `case`/`switch` tag) to give event-specific guidance.
    /// The merge_state_changed branch tells the agent to merge the default branch.
    @Test func defaultEventPromptBranchesOnEventType() throws {
        let event = ChannelServerMessage.event(
            type: "merge_state_changed",
            attrs: ["pr_number": "42", "from": "clean", "to": "dirty"],
            body: "PR #42 mergeability: clean → dirty"
        )
        let result = EventBodyRenderer.split(
            event: event,
            recipientWorktreePath: "/r/alice",
            subjectWorktreePath: "/r/alice",
            repos: [
                RepoEntry(
                    path: "/r",
                    displayName: "r",
                    worktrees: [
                        WorktreeEntry(path: "/r",       branch: "main",  state: .running),
                        WorktreeEntry(path: "/r/alice", branch: "alice", state: .running),
                    ]
                )
            ],
            templateString: DefaultPrompts.eventPrompt
        )
        let prompt = try #require(result.agentPrompt)
        #expect(prompt.contains("merge the default branch"))
        // Sanity: the unrelated `pr_state_changed` branch must not have rendered.
        #expect(!prompt.contains("react to the new state"))
        #expect(!prompt.contains("automated team event"))
        #expect(!prompt.contains("your own worktree"))
        let expected = """
        PR #42 mergeability: clean → dirty
        If the branch no longer merges cleanly, merge the default branch and resolve conflicts.
        """
        #expect(prompt == expected)
    }

    @Test func defaultEventPromptAddsGuidanceOnlyForActionableFailures() throws {
        let agent = EventBodyRenderer.makeAgentContext(
            branch: "alice",
            isMainWorktree: false,
            thisWorktree: true
        )
        func render(type: String, from: String, to: String, body: String) -> String? {
            EventBodyRenderer.renderAgentTemplate(
                DefaultPrompts.eventPrompt,
                agent: agent,
                body: body,
                event: [
                    "type": type,
                    "attrs": ["from": from, "to": to],
                    "body": body,
                ]
            )
        }

        #expect(render(
            type: "ci_conclusion_changed",
            from: "pending",
            to: "failure",
            body: "CI on PR #42: pending → failure"
        ) == "CI on PR #42: pending → failure\nInvestigate the failed checks and push a fix.")
        #expect(render(
            type: "ci_conclusion_changed",
            from: "failure",
            to: "pending",
            body: "CI on PR #42: failure → pending"
        ) == "CI on PR #42: failure → pending")
        #expect(render(
            type: "pr_state_changed",
            from: "open",
            to: "merged",
            body: "PR #42 state changed: open → merged"
        ) == "PR #42 state changed: open → merged")
    }

    @Test("""
    @spec TEAM-1.13: When the user activates Restore Graftty Default for the per-event prompt editor, the application shall immediately replace the editor text with the built-in prompt and remove the persistent `UserDefaults` key so later built-in updates continue to apply.
    """)
    func restoreButtonRepopulatesEditorAndRemovesOverride() {
        let suite = "AgentsSettingsPaneTests-Restore-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.register(defaults: DefaultPrompts.registrations)
        var eventEditor = "custom event"
        defaults.set(eventEditor, forKey: SettingsKeys.teamPrompt)
        #expect(defaults.string(forKey: SettingsKeys.teamPrompt) == "custom event")

        DefaultPrompts.restoreEventPrompt(in: defaults) {
            eventEditor = $0
            defaults.set($0, forKey: SettingsKeys.teamPrompt)
        }

        #expect(eventEditor == DefaultPrompts.eventPrompt)
        #expect(defaults.string(forKey: SettingsKeys.teamPrompt) == DefaultPrompts.eventPrompt)
        let persisted = defaults.persistentDomain(forName: suite) ?? [:]
        #expect(persisted[SettingsKeys.teamPrompt] == nil)
    }

    @Test("""
    @spec AGENT-6.46: While the current Codex and Claude provider plugin integration is not installed, the Agents Settings pane shall warn that agents will not be connected to Graftty until the plugins are installed and offer the install action; once the current integration is installed, the warning shall disappear.
    """)
    func warnsUntilProviderPluginsAreInstalled() throws {
        let suite = "AgentsSettingsPaneTests-PluginWarning-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let warning = try #require(AgentsSettingsPane.missingPluginsWarning(in: defaults))
        #expect(warning.contains("won't be connected to Graftty"))
        #expect(warning.contains("Install"))

        defaults.set(
            AgentPluginInstaller.integrationRevision - 1,
            forKey: SettingsKeys.agentPluginInstalledRevision
        )
        #expect(AgentsSettingsPane.missingPluginsWarning(in: defaults) != nil)

        AgentPluginInstallOfferPolicy.recordInstalled(in: defaults, buildVersion: nil)
        #expect(AgentsSettingsPane.missingPluginsWarning(in: defaults) == nil)
    }

    @Test("""
    @spec AGENT-6.173: When live provider plugin statuses are inspected in Agents Settings, the application shall treat the integration as installed once at least one Codex or Claude provider is installed and no available Codex or Claude provider remains uninstalled or errored, and shall select only available providers for bulk installation.
    """)
    func liveProviderStatusesDriveIntegrationStateAndBulkSelection() {
        #expect(AgentsSettingsPane.isIntegrationSatisfied(by: [
            .codex: .installed, .claude: .cliNotFound, .antigravity: .installed
        ]))
        #expect(AgentsSettingsPane.isIntegrationSatisfied(by: [
            .codex: .disabled, .claude: .installed, .antigravity: .cliNotFound
        ]))
        #expect(!AgentsSettingsPane.isIntegrationSatisfied(by: [
            .codex: .notInstalled, .claude: .installed, .antigravity: .installed
        ]))
        #expect(!AgentsSettingsPane.isIntegrationSatisfied(by: [
            .codex: .error("boom"), .claude: .installed, .antigravity: .installed
        ]))
        #expect(!AgentsSettingsPane.isIntegrationSatisfied(by: [
            .codex: .cliNotFound, .claude: .cliNotFound, .antigravity: .installed
        ]))

        #expect(AgentsSettingsPane.availableProviders(in: [
            .codex: .installed, .claude: .cliNotFound, .antigravity: .notInstalled
        ]) == [.codex, .antigravity])
        #expect(AgentsSettingsPane.availableProviders(in: [
            .codex: .cliNotFound, .claude: .cliNotFound, .antigravity: .cliNotFound
        ]).isEmpty)
    }

    @Test("""
    @spec AGENT-6.178: When an installation started from Agents Settings completes, the application shall advance the Codex and Claude automatic-refresh build checkpoint only if that installation installed every enabled Codex and Claude plugin, and shall advance the Antigravity build checkpoint only if it installed the Antigravity plugin, so that a plugin it did not install is still refreshed on the next launch.
    """)
    func buildCheckpointsAdvanceOnlyForPluginsTheInstallationInstalled() {
        typealias Checkpoints = AgentsSettingsPane.InstallCheckpoints
        let allEnabled: [AgentPluginProvider: AgentPluginProviderStatus] = [
            .codex: .installed, .claude: .installed, .antigravity: .installed
        ]

        // A Codex install that failed, or was never attempted, leaves an older
        // enabled plugin behind. Live status still reads installed, so only the
        // launch refresh can bring it to this build.
        #expect(AgentsSettingsPane.checkpoints(afterInstalling: [.claude, .antigravity], statuses: allEnabled)
            == Checkpoints(recordsIntegration: true, advancesIntegrationBuild: false, advancesAntigravityBuild: true))
        #expect(AgentsSettingsPane.checkpoints(afterInstalling: [.claude], statuses: allEnabled)
            == Checkpoints(recordsIntegration: true, advancesIntegrationBuild: false, advancesAntigravityBuild: false))
        #expect(AgentsSettingsPane.checkpoints(afterInstalling: [.antigravity], statuses: allEnabled)
            == Checkpoints(recordsIntegration: true, advancesIntegrationBuild: false, advancesAntigravityBuild: true))
        #expect(AgentsSettingsPane.checkpoints(afterInstalling: [.codex, .claude], statuses: allEnabled)
            == Checkpoints(recordsIntegration: true, advancesIntegrationBuild: true, advancesAntigravityBuild: false))

        // Disabled and unavailable providers are never refreshed, so they do
        // not hold the checkpoint back.
        #expect(AgentsSettingsPane.checkpoints(afterInstalling: [.claude], statuses: [
            .codex: .disabled, .claude: .installed, .antigravity: .cliNotFound
        ]) == Checkpoints(recordsIntegration: true, advancesIntegrationBuild: true, advancesAntigravityBuild: false))
        #expect(AgentsSettingsPane.checkpoints(afterInstalling: [.claude], statuses: [
            .codex: .notInstalled, .claude: .installed, .antigravity: .installed
        ]) == Checkpoints(recordsIntegration: false, advancesIntegrationBuild: false, advancesAntigravityBuild: false))
    }

    @Test("""
    @spec AGENT-6.350: If a provider plugin installation started from Agents Settings fails, then the application shall show every failure in full and point once to the manual setup commands below it on the same page.
    """)
    func failedInstallPointsToTheCommandsOnThisPage() {
        let status = AgentsSettingsPane.setupStatus(failures: [
            "Codex: codex was not found on Graftty's PATH.", "Claude: claude was not found on Graftty's PATH.",
        ])
        #expect(status == "Codex: codex was not found on Graftty's PATH. Claude: claude was not found on Graftty's PATH. "
            + "Fix the problem and try again, or use the manual setup commands below.")
    }

    @Test("""
    @spec TEAM-1.17: The Agents Settings routing matrix shall present all eight routable events (four PR/CI/merge events and four opt-in lifecycle events) with recipient toggles and a per-row Delivery mode selector that is disabled whenever a row has no recipients selected.
    """)
    func routingMatrixCoversAllEightEventsAndDisablesDeliveryPickerWhenEmpty() {
        let rows = ChannelRoutingMatrixView.rows
        #expect(rows.count == 8)
        #expect(rows.map(\.event) == RoutableEvent.allCases)
        #expect(rows.first { $0.event == .mergabilityChanged }?.label == "Mergeability changed")

        var prefs = TeamEventRoutingPreferences()
        for row in rows {
            let recipients = prefs[keyPath: row.keyPath]
            let isLifecycle = [
                RoutableEvent.autoTrackFailed,
                .worktreeAskPending,
                .worktreeBlockerChanged,
                .agentLifecycle,
            ].contains(row.event)
            #expect(ChannelRoutingMatrixView.isDeliveryDisabled(for: row, in: prefs) == recipients.isEmpty)
            #expect(ChannelRoutingMatrixView.isDeliveryDisabled(for: row, in: prefs) == isLifecycle)
        }

        prefs.autoTrackFailed = [.root]
        let autoTrackRow = rows.first { $0.event == .autoTrackFailed }!
        #expect(!ChannelRoutingMatrixView.isDeliveryDisabled(for: autoTrackRow, in: prefs))

        // Activity feed rows resolve distinct non-default icons for the 4 new lifecycle wire types.
        let kinds = [
            TeamChannelEvents.WireType.autoTrackFailed,
            TeamChannelEvents.WireType.worktreeAskPending,
            TeamChannelEvents.WireType.worktreeBlockerChanged,
            TeamChannelEvents.WireType.agentLifecycle,
        ]
        for kind in kinds {
            let message = TeamInboxMessage(
                id: "id-\(kind)",
                batchID: nil,
                createdAt: Date(timeIntervalSince1970: 100),
                team: "repo",
                repoPath: "/repo",
                from: .system(repoPath: "/repo"),
                to: TeamInboxEndpoint(member: "main", worktree: "/repo", runtime: nil),
                priority: .normal,
                kind: kind,
                body: "event body",
                deliveryMode: .quiet
            )
            if case .system(_, let iconName, _, _) = ActivityFeedRow.resolve(message) {
                #expect(iconName != "info.circle")
            } else {
                Issue.record("Expected .system ActivityFeedRow for \(kind)")
            }
        }
    }
}
