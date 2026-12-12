import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("TeamEventDispatcher")
struct TeamEventDispatcherTests {
    @Test("@spec TEAM-5.1: When team_message is dispatched, the application shall append exactly one inbox row addressed to the named recipient.")
    func teamMessageWritesOneRowToRecipient() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])
        let inbox = TeamInbox(rootDirectory: root)
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { TeamEventRoutingPreferences() },
            templateProvider: { "" }
        )

        try dispatcher.dispatchTeamMessage(
            fromWorktree: "/repo/.worktrees/alice",
            to: "main",
            text: "ping",
            priority: .normal,
            repos: [repo]
        )

        let team = TeamLookup.team(for: "/repo/.worktrees/alice", in: [repo])!
        let messages = try inbox.messages(teamID: TeamLookup.id(of: team))
        #expect(messages.count == 1)
        #expect(messages.first?.from.member == "alice")
        #expect(messages.first?.to.member == "main")
        #expect(messages.first?.body == "ping")
        #expect(messages.first?.kind == "team_message")
    }

    @Test("@spec TEAM-5.5: When PRStatusStore fires pr_state_changed (non-merged), the dispatcher shall write one inbox row per recipient resolved via the prStateChanged matrix row.")
    func prStateChangedFansOutPerMatrix() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice", "bob"])
        let inbox = TeamInbox(rootDirectory: root)
        let prefs = TeamEventRoutingPreferences(
            prStateChanged: [.worktree, .otherWorktrees],
            prMerged: [.root],
            ciConclusionChanged: [.worktree],
            mergabilityChanged: [.worktree]
        )
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { prefs },
            templateProvider: { "" }
        )

        let event = ChannelServerMessage.event(
            type: TeamChannelEvents.WireType.prStateChanged,
            attrs: ["worktree": "/repo/.worktrees/alice", "to": "open", "from": "draft", "pr_number": "42", "pr_url": "https://x", "provider": "github", "repo": "x/y"],
            body: "PR #42 state changed: draft → open"
        )

        try dispatcher.dispatchRoutableEvent(
            event,
            subjectWorktreePath: "/repo/.worktrees/alice",
            repos: [repo]
        )

        let team = TeamLookup.team(for: "/repo/.worktrees/alice", in: [repo])!
        let messages = try inbox.messages(teamID: TeamLookup.id(of: team))
        #expect(messages.count == 2)
        let recipientPaths = Set(messages.map { $0.to.worktree })
        #expect(recipientPaths == ["/repo/.worktrees/alice", "/repo/.worktrees/bob"])
        #expect(messages.allSatisfy { $0.kind == "pr_state_changed" })
        #expect(messages.allSatisfy { $0.from.member == "system" })
    }

    @Test("@spec TEAM-5.9: When pr_state_changed fires in a single-worktree repo, the dispatcher shall write the row to the subject worktree iff .worktree is in the matrix row.")
    func prStateChangedSingleWorktreeRepo() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main"])
        let inbox = TeamInbox(rootDirectory: root)
        let prefs = TeamEventRoutingPreferences(
            prStateChanged: [.worktree],
            prMerged: [.root],
            ciConclusionChanged: [.worktree],
            mergabilityChanged: [.worktree]
        )
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { prefs },
            templateProvider: { "" }
        )

        let event = ChannelServerMessage.event(
            type: TeamChannelEvents.WireType.prStateChanged,
            attrs: ["worktree": "/repo", "to": "open", "from": "draft", "pr_number": "42", "pr_url": "https://x", "provider": "github", "repo": "x/y"],
            body: "PR #42"
        )

        try dispatcher.dispatchRoutableEvent(event, subjectWorktreePath: "/repo", repos: [repo])

        let messages = try inbox.messages(teamID: TeamLookup.id(forRepoPath: "/repo"))
        #expect(messages.count == 1)
        #expect(messages.first?.to.worktree == "/repo")
    }

    @Test("@spec TEAM-5.6: When pr_state_changed has attrs.to == 'merged', the dispatcher shall use the prMerged matrix row.")
    func prMergedUsesMergedRow() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])
        let inbox = TeamInbox(rootDirectory: root)
        let prefs = TeamEventRoutingPreferences(
            prStateChanged: [],
            prMerged: [.root],
            ciConclusionChanged: [],
            mergabilityChanged: []
        )
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { prefs },
            templateProvider: { "" }
        )

        let event = ChannelServerMessage.event(
            type: TeamChannelEvents.WireType.prStateChanged,
            attrs: ["worktree": "/repo/.worktrees/alice", "to": "merged", "from": "open", "pr_number": "42", "pr_url": "https://x", "provider": "github", "repo": "x/y"],
            body: "PR #42 state changed: open → merged"
        )

        try dispatcher.dispatchRoutableEvent(
            event,
            subjectWorktreePath: "/repo/.worktrees/alice",
            repos: [repo]
        )

        let team = TeamLookup.team(for: "/repo/.worktrees/alice", in: [repo])!
        let messages = try inbox.messages(teamID: TeamLookup.id(of: team))
        #expect(messages.count == 1)
        #expect(messages.first?.to.worktree == "/repo")
    }

    @Test("@spec TEAM-5.7: When a worktree joins a team-enabled repo, the dispatcher shall append one team_member_joined inbox row addressed to the main worktree.")
    func memberJoinedAddressesMainWorktree() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])
        let inbox = TeamInbox(rootDirectory: root)
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { TeamEventRoutingPreferences() },
            templateProvider: { "" }
        )

        try dispatcher.dispatchMemberJoined(
            joinerWorktreePath: "/repo/.worktrees/alice",
            repos: [repo]
        )

        let team = TeamLookup.team(for: "/repo", in: [repo])!
        let messages = try inbox.messages(teamID: TeamLookup.id(of: team))
        #expect(messages.count == 1)
        #expect(messages.first?.to.worktree == "/repo")
        #expect(messages.first?.kind == "team_member_joined")
        #expect(messages.first?.from.member == "system")
    }

    @Test("@spec TEAM-5.10: When a team_message is dispatched, the application shall store its authored body verbatim and shall not apply the automated-event teamPrompt template.")
    func teamMessageBypassesTeamPromptTemplate() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])
        let inbox = TeamInbox(rootDirectory: root)
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { TeamEventRoutingPreferences() },
            templateProvider: { "From {{ agent.branch }}:" }
        )

        let message = try dispatcher.dispatchTeamMessage(
            fromWorktree: "/repo",
            to: "alice",
            text: "ping",
            priority: .normal,
            repos: [repo]
        )

        let resolved = try #require(message)
        #expect(resolved.body == "ping")
        #expect(resolved.agentPrompt == nil)
    }

    @Test("@spec TEAM-5.12: When a routable event is dispatched and the user's teamPrompt template is non-empty, the dispatcher shall write the inbox row with the original event body intact and the rendered per-recipient prompt stored separately as agentPrompt.")
    func routableEventStoresBodyAndAgentPromptSeparately() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])
        let inbox = TeamInbox(rootDirectory: root)
        let prefs = TeamEventRoutingPreferences(
            prStateChanged: [.worktree],
            prMerged: [.root],
            ciConclusionChanged: [.worktree],
            mergabilityChanged: [.worktree]
        )
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { prefs },
            templateProvider: { "Hello {{ agent.branch }}." }
        )

        let body = "PR #42 state changed: draft → open"
        let event = ChannelServerMessage.event(
            type: TeamChannelEvents.WireType.prStateChanged,
            attrs: ["worktree": "/repo/.worktrees/alice", "to": "open", "from": "draft", "pr_number": "42", "pr_url": "https://x", "provider": "github", "repo": "x/y"],
            body: body
        )

        try dispatcher.dispatchRoutableEvent(
            event,
            subjectWorktreePath: "/repo/.worktrees/alice",
            repos: [repo]
        )

        let team = TeamLookup.team(for: "/repo/.worktrees/alice", in: [repo])!
        let messages = try inbox.messages(teamID: TeamLookup.id(of: team))
        #expect(messages.count == 1)
        let row = try #require(messages.first)
        // Body field carries the original event body — no prelude, no
        // agent prompt mixed in.
        #expect(row.body == body)
        // Rendered prompt is split out into agentPrompt. The template
        // includes `{{ agent.branch }}` (proves the template ran) and
        // the auto-append wires the body in too.
        #expect(row.agentPrompt?.contains("Hello alice.") == true)
        #expect(row.agentPrompt?.contains(body) == true)
    }

    @Test("@spec TEAM-5.11: When a team_broadcast is dispatched, the application shall write one authored team_message row per non-sender team member without applying the automated-event teamPrompt template.")
    func teamBroadcastFansOutPerRecipient() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice", "bob"])
        let inbox = TeamInbox(rootDirectory: root)
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { TeamEventRoutingPreferences() },
            templateProvider: { "AUTOMATED EVENT: {{ agent.branch }}" }
        )

        let messages = try dispatcher.dispatchTeamBroadcast(
            fromWorktree: "/repo/.worktrees/alice",
            text: "heads up",
            priority: .urgent,
            repos: [repo]
        )

        #expect(messages.count == 2)
        let recipients = Set(messages.map(\.to.member))
        #expect(recipients == ["main", "bob"])
        #expect(messages.allSatisfy { $0.from.member == "alice" })
        #expect(messages.allSatisfy { $0.kind == "team_message" })
        #expect(messages.allSatisfy { $0.body == "heads up" })
        #expect(messages.allSatisfy { $0.agentPrompt == nil })
        #expect(Set(messages.compactMap(\.batchID)).count == 1)
    }

    @Test("@spec TEAM-5.8: When a worktree is removed from a team-enabled repo (collapsing to one worktree), the dispatcher shall still append one team_member_left inbox row addressed to the main worktree.")
    func memberLeftAddressesMainWorktreeEvenWhenTeamShrinks() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main"])  // alice is gone
        let inbox = TeamInbox(rootDirectory: root)
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { TeamEventRoutingPreferences() },
            templateProvider: { "" }
        )

        try dispatcher.dispatchMemberLeft(
            leaverBranch: "alice",
            leaverWorktreePath: "/repo/.worktrees/alice",
            reason: .removed,
            repos: [repo]
        )

        let teamID = TeamLookup.id(forRepoPath: "/repo")
        let messages = try inbox.messages(teamID: teamID)
        #expect(messages.count == 1)
        #expect(messages.first?.to.worktree == "/repo")
        #expect(messages.first?.kind == "team_member_left")
    }

    @Test("@spec GIT-6.11: When an automatic main-checkout pull hands off unfinished work, the application shall append one auto_track_handoff inbox row to the main worktree naming the stash commit, the apply and drop-by-index commands for that commit, and Git's error, without suggesting git stash pop, and shall raise a sidebar notice on the main worktree.")
    func autoTrackHandoffAddressesMainWorktree() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main"])
        let inbox = TeamInbox(rootDirectory: root)
        let dispatcher = TeamEventDispatcher(inbox: inbox, preferencesProvider: { TeamEventRoutingPreferences() },
                                             templateProvider: { "" })
        let commit = String(repeating: "c", count: 40)
        let handoff = GitAutoTracking.PullHandoff(path: "/repo", branch: "main", stash: .unapplied(commit: commit),
                                                  detail: "CONFLICT (content): Merge conflict in file.txt")
        try dispatcher.dispatchAutoTrackHandoff(handoff, repos: [repo])
        try dispatcher.dispatchAutoTrackHandoff(.init(path: "/elsewhere", branch: "main", stash: nil, detail: "x"), repos: [repo])

        let messages = try inbox.messages(teamID: TeamLookup.id(forRepoPath: "/repo"))
        let message = try #require(messages.first)
        #expect(messages.count == 1)
        #expect(message.kind == "auto_track_handoff")
        #expect(message.to.worktree == "/repo")
        #expect(message.body.contains("git stash apply \(commit)"))
        #expect(message.body.contains("git stash drop stash@{<index>}"))
        #expect(message.body.contains("CONFLICT (content): Merge conflict in file.txt"))
        #expect(message.body.contains("Do not use `git stash pop`"))

        var repos = [repo]
        GitAutoTracking.raiseNotice(for: handoff, in: &repos, at: Date(timeIntervalSince1970: 1))
        let attention = try #require(repos[0].worktrees.first(where: { $0.path == "/repo" })?.attention)
        #expect(attention.text == "Auto-track pull stashed changes")
        #expect(Attention.isValidText(attention.text))
        GitAutoTracking.raiseNotice(for: .init(path: "/repo", branch: "main", stash: nil, detail: "x"), in: &repos, at: Date())
        #expect(repos[0].worktrees.first(where: { $0.path == "/repo" })?.attention?.text == "Auto-track pull failed")
    }

    @Test("@spec GIT-6.17: When an automatic merge into a linked worktree hands off a conflict or a warning, the application shall append one auto_track_handoff inbox row to that linked worktree naming the default branch, the files or Git's report, and how to check the branch against the default branch, and shall raise a sidebar notice on that worktree.")
    func autoTrackMergeHandoffAddressesLinkedWorktree() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "lane"])
        let lane = "/repo/.worktrees/lane"
        let inbox = TeamInbox(rootDirectory: root)
        let dispatcher = TeamEventDispatcher(inbox: inbox, preferencesProvider: { TeamEventRoutingPreferences() },
                                             templateProvider: { "" })
        let conflict = GitAutoTracking.PullHandoff(path: lane, branch: "main", stash: nil,
                                                   detail: "CONFLICT (content): Merge conflict in file.txt", kind: .mergeConflict)
        let drift = GitAutoTracking.PullHandoff(path: lane, branch: "main", stash: nil,
                                                detail: "file.txt", kind: .mergeDrift(files: ["file.txt"]))
        try dispatcher.dispatchAutoTrackHandoff(conflict, repos: [repo])
        try dispatcher.dispatchAutoTrackHandoff(drift, repos: [repo])

        let messages = try inbox.messages(teamID: TeamLookup.id(forRepoPath: "/repo"))
        #expect(messages.count == 2)
        #expect(messages.allSatisfy { $0.kind == "auto_track_handoff" && $0.to.worktree == lane && $0.to.member == "lane" })
        let conflictBody = try #require(messages.first?.body)
        #expect(conflictBody.contains("aborted the merge"))
        #expect(conflictBody.contains("CONFLICT (content): Merge conflict in file.txt"))
        #expect(conflictBody.contains("git diff --stat main"))
        let driftBody = try #require(messages.last?.body)
        #expect(driftBody.contains("file.txt"))
        #expect(driftBody.contains("git checkout main -- <file>"))
        #expect(!driftBody.contains("stash"))

        var repos = [repo]
        GitAutoTracking.raiseNotice(for: conflict, in: &repos, at: Date(timeIntervalSince1970: 1))
        let attention = try #require(repos[0].worktrees.first(where: { $0.path == lane })?.attention)
        #expect(attention.text == "Auto-track merge stopped on a conflict")
        #expect(Attention.isValidText(attention.text))
        GitAutoTracking.raiseNotice(for: drift, in: &repos, at: Date())
        let warning = try #require(repos[0].worktrees.first(where: { $0.path == lane })?.attention?.text)
        #expect(warning == "Auto-track merge: 1 file differs from main")
        #expect(Attention.isValidText(warning))
        #expect(repos[0].worktrees[0].attention == nil)
    }

    @Test func autoTrackHandoffWithoutStashCoversMergeInProgress() throws {
        let event = TeamChannelEvents.autoTrackHandoff(.init(path: "/repo", branch: "main", stash: nil, detail: "CONFLICT"))
        guard case let .event(_, _, body) = event else { throw CancellationError() }
        // A clean checkout can still stop mid-merge; pulling again would fail.
        #expect(body.contains("If it left a merge in progress, finish or abort it"))
        #expect(!body.contains("still in the working tree"))
    }

    @Test("""
    @spec AGENT-6.20: When the dispatcher writes a routable-event system row that carries a provider attribute, the application shall persist that provider on the inbox row as its source.
    """)
    func routableEventPersistsProviderSource() throws {
        let root = try makeTempDir()
        let repo = TeamTestFixtures.makeRepo(path: "/repo", displayName: "repo", branches: ["main", "alice"])
        let inbox = TeamInbox(rootDirectory: root)
        let prefs = TeamEventRoutingPreferences(
            prStateChanged: [.worktree],
            prMerged: [],
            ciConclusionChanged: [],
            mergabilityChanged: []
        )
        let dispatcher = TeamEventDispatcher(
            inbox: inbox,
            preferencesProvider: { prefs },
            templateProvider: { "" }
        )
        let event = ChannelServerMessage.event(
            type: TeamChannelEvents.WireType.prStateChanged,
            attrs: ["worktree": "/repo/.worktrees/alice", "to": "open", "from": "draft", "pr_number": "42", "pr_url": "https://x", "provider": "github", "repo": "x/y"],
            body: "PR #42 state changed: draft → open"
        )

        try dispatcher.dispatchRoutableEvent(
            event,
            subjectWorktreePath: "/repo/.worktrees/alice",
            repos: [repo]
        )

        let messages = try inbox.messages(teamID: TeamLookup.id(forRepoPath: "/repo"))
        #expect(!messages.isEmpty)
        #expect(messages.allSatisfy { $0.source == "github" })
    }
}
