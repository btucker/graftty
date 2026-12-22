import Foundation
import Testing
@testable import GrafttyProtocol

@Suite("PanesStateV3")
struct PanesStateV3Tests {
    @Test("Equal rows have one revision, however their set of installed agents was built.")
    func revisionIgnoresSetOrder() {
        // Set order depends on the storage of each instance, so keep them all alive.
        let snapshots = (0..<50).map { _ in
            var row = WorktreePanes(path: "/repo/main", displayName: "main", repoDisplayName: "repo", displayBranch: "main",
                                    state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
            row.installedAgents = Set(["codex", "claude", "antigravity"].map { $0 })
            return PanesStateV3Snapshot.make(worktrees: [row], sidebar: nil)
        }
        #expect(Set(snapshots.map(\.revision)).count == 1)
    }

    @Test("@spec REMOTE-37.1: When panes-state-v3 projects a worktree for the wire, it shall omit cold detail fields and strip host-internal historyReceipts, consumedLaunchInputIDs, and launchExpectations from both hot frames and on-demand WorktreeDetail payloads, while applying the fetched detail shall restore full context and timeline state.")
    func hotColdSplitAndHydration() throws {
        var brief = WorktreeBrief(
            recap: AttentionRecap(
                title: "Protocol Phase 3",
                context: "Delta snapshots and hot/cold split",
                completed: "Designed v3 framing",
                next: "Run loopback tests",
                decisions: ["Keep sidebar hot"],
                historyEntry: .init(headline: "Split hot and cold payloads", detail: "Omit history from sidebar frames")
            ),
            at: Date(timeIntervalSince1970: 1_750_000_000),
            codeChurn: .init(insertions: 120, deletions: 40, filesChanged: 5)
        )
        var sparse = WorktreeContextUpdate()
        sparse.receiptID = UUID()
        sparse.historyEntry = .init(headline: "Added delta ring buffer", detail: "Supports reconnect resume")
        var receiptRecap = AttentionRecap(title: "Protocol Phase 3", completed: "Added ring buffer", next: "Test")
        receiptRecap.contextUpdate = sparse
        brief.update(receiptRecap, at: Date(timeIntervalSince1970: 1_750_000_100), codeChurn: .init(insertions: 180, deletions: 50, filesChanged: 7))

        var history = WorktreeHistory(origin: .init(date: Date(timeIntervalSince1970: 1_749_999_000), source: .user))
        history.expectLaunchPrompt("hidden launch prompt", runtime: "codex")
        let suppressedInput = WorktreeHistory.UserInput(text: "hidden launch prompt", at: Date(timeIntervalSince1970: 1_749_999_010), runtime: "codex")
        history.record(suppressedInput)
        history.expectLaunchPrompt("pending launch expectation", runtime: "claude")
        let visibleInput = WorktreeHistory.UserInput(text: "Implement panes-state-v3", at: Date(timeIntervalSince1970: 1_749_999_020), runtime: "codex")
        history.record(visibleInput)
        history.record(.init(id: "resp-1", text: String(repeating: "Detailed response text. ", count: 200), at: Date(timeIntervalSince1970: 1_749_999_050), runtime: "codex", sessionID: "s1", isFinal: true))

        let stop = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSince1970: 1_750_000_100),
            recap: AttentionRecap(title: "Protocol Phase 3", completed: "Ready", next: "Review", need: "Ship it?")
        )

        var progress = WorktreeCreationProgress(operationID: "op-1", startedAt: Date(timeIntervalSince1970: 1_749_998_000))
        progress.phase = .git
        progress.output = String(repeating: "Cloning submodule...\n", count: 500)
        progress.outputTruncated = true

        var agent = AgentSessionInfo(
            id: "agent-1",
            name: "Implementer",
            provider: "codex",
            status: "running",
            sessionName: "graftty-a1",
            result: String(repeating: "Full completion summary ", count: 40),
            previousResults: ["Previous turn 1", "Previous turn 2"]
        )
        agent.role = "Implement Phase 3"
        agent.previousRoles = [.init(text: "Researcher", timestamp: 1_749_999_000)]
        agent.milestones = [.init(id: UUID(), timestamp: 1_750_000_050, title: "Built delta engine", completed: "Added diff/apply", decisions: [])]
        agent.launchSource = AgentLaunchSource(
            launcherName: "Lead",
            launcherWorktreePath: "/repo/main",
            launcherWorktreeName: "main",
            launchedAt: Date(timeIntervalSince1970: 1_749_999_000),
            words: "Full launch prompt text"
        )
        agent.isPrimary = true

        let metadata = SidebarWorktreeMetadata(
            id: "dev-a:repo:/repo/wt",
            projectID: "dev-a:repo",
            unseenAgentStop: stop,
            lastAgentStop: stop,
            brief: brief,
            history: history,
            emoji: "🔺",
            isPinned: true
        )

        let full = WorktreePanes(
            path: "/repo/wt",
            displayName: "wt",
            repoDisplayName: "repo",
            repositoryID: "/repo",
            displayBranch: "protocol-phase-3",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: .init(ahead: 2, behind: 0, hasUncommittedChanges: true, baseRef: "main"),
            attentionText: "Needs input",
            layout: .leaf(sessionName: "graftty-a1", title: "codex", attentionText: nil, isBusy: true, attentionSource: nil),
            origin: WorktreeOrigin(deviceID: RemoteDeviceID(value: "dev-a"), deviceLabel: "Mac A", relayDepth: 0),
            sidebar: metadata,
            creationProgress: progress,
            agents: [agent]
        )

        let (hot, detail) = full.hotColdSplit()

        // Hot wire JSON must never leak host-internal state or cold payloads.
        let hotJSON = try String(decoding: JSONEncoder.shared.encode(hot), as: UTF8.self)
        #expect(!hotJSON.contains("historyReceipts"))
        #expect(!hotJSON.contains("consumedLaunchInputIDs"))
        #expect(!hotJSON.contains("launchExpectations"))
        #expect(!hotJSON.contains("Detailed response text"))
        #expect(!hotJSON.contains("Cloning submodule"))
        #expect(!hotJSON.contains("Full launch prompt text"))
        #expect(!hotJSON.contains("Full completion summary"))
        #expect(!hotJSON.contains("Built delta engine"))

        // Hot fields remain intact.
        #expect(hot.sidebar?.brief?.title == "Protocol Phase 3")
        #expect(hot.sidebar?.brief?.completed == "Designed v3 framing")
        #expect(hot.sidebar?.brief?.history.isEmpty == true)
        #expect(hot.sidebar?.history == nil)
        #expect(hot.sidebar?.lastAgentStop == nil) // deduped against identical unseenAgentStop
        #expect(hot.sidebar?.unseenAgentStop == stop)
        #expect(hot.sidebar?.detailRevision == detail.revision)
        #expect(!detail.revision.isEmpty)
        #expect(hot.creationProgress?.phase == .git)
        #expect(hot.creationProgress?.output.isEmpty == true)
        #expect(hot.agents?.first?.role == "Implement Phase 3")
        #expect(hot.agents?.first?.milestones == nil)
        #expect(hot.agents?.first?.launchSource == nil)
        #expect(hot.agents?.first?.result == nil)

        // Cold detail JSON must also never leak host-internal state.
        let detailJSON = try String(decoding: JSONEncoder.shared.encode(detail), as: UTF8.self)
        #expect(!detailJSON.contains("historyReceipts"))
        #expect(!detailJSON.contains("consumedLaunchInputIDs"))
        #expect(!detailJSON.contains("launchExpectations"))

        // Multi-hop idempotency: running hotColdSplit() on an already-hot row keeps detailRevision.
        let (reHot, _) = hot.hotColdSplit()
        #expect(reHot.sidebar?.detailRevision == detail.revision)

        // Applying cold detail restores timeline, milestones, launchSource, results, and creation output.
        let hydrated = hot.applying(detail: detail)
        #expect(hydrated.sidebar?.history?.inputs.map(\.text) == ["Implement panes-state-v3"])
        #expect(hydrated.sidebar?.history?.responses.count == 1)
        #expect(hydrated.sidebar?.brief?.history.count == 2)
        #expect(hydrated.creationProgress?.output == progress.output)
        #expect(hydrated.agents?.first?.result == agent.result)
        #expect(hydrated.agents?.first?.previousResults == agent.previousResults)
        #expect(hydrated.agents?.first?.milestones == agent.milestones)
        #expect(hydrated.agents?.first?.launchSource == agent.launchSource)
        #expect(hydrated.agents?.first?.previousRoles == agent.previousRoles)

        // Size check: hot JSON is dramatically smaller than full JSON.
        let fullBytes = try JSONEncoder.shared.encode(full).count
        let hotBytes = try JSONEncoder.shared.encode(hot).count
        #expect(hotBytes < fullBytes / 4)

        // Authoritative re-hydration: applying an empty detail clears stale cold fields.
        let cleared = hydrated.applying(detail: WorktreeDetail(revision: ""))
        #expect(cleared.sidebar?.history == nil)
        #expect(cleared.sidebar?.brief?.history.isEmpty == true)
        #expect(cleared.creationProgress?.output.isEmpty == true)
        #expect(cleared.agents?.first?.result == nil)

        // Host-internal-only WorktreeHistory (no visible timeline content) must not produce a detailRevision.
        var internalOnlyHistory = WorktreeHistory()
        internalOnlyHistory.expectLaunchPrompt("staged prompt", runtime: "codex")
        let internalOnlyRow = WorktreePanes(
            path: "/repo/internal-only", displayName: "internal-only", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: SidebarWorktreeMetadata(id: "dev-a:repo:/repo/internal-only", projectID: "dev-a:repo", history: internalOnlyHistory)
        )
        let (internalHot, internalDetail) = internalOnlyRow.hotColdSplit()
        #expect(internalDetail.isEmpty)
        #expect(internalHot.sidebar?.detailRevision == nil)
        #expect(internalOnlyRow.worktreeDetailResult(knownRevision: nil) == .empty)
    }

    @Test("@spec REMOTE-37.2: When panes-state-v3 diffs and applies snapshots, single-worktree updates, additions, removals, reorders, and unchanged resumes shall converge identically while mismatched base revisions are rejected and v3 wire envelopes round-trip cleanly.")
    func deltaConvergenceAndWireRoundTrip() throws {
        func row(_ name: String, title: String = "shell", busy: Bool = false) -> WorktreePanes {
            WorktreePanes(
                path: "/repo/\(name)",
                displayName: name,
                repoDisplayName: "repo",
                displayBranch: name,
                state: .running,
                isMainCheckout: name == "main",
                prBadge: nil,
                stats: nil,
                attentionText: nil,
                layout: .leaf(sessionName: "s-\(name)", title: title, attentionText: nil, isBusy: busy, attentionSource: nil)
            )
        }

        let sidebarA = SidebarSnapshot(projects: [
            SidebarProject(id: "dev:repo", repositoryID: "/repo", name: "repo")
        ])
        let s1 = PanesStateV3Snapshot.make(worktrees: [row("main"), row("feat-1"), row("feat-2")], sidebar: sidebarA)

        // 1. Unchanged resume emits 0 worktrees.
        let unchanged = try #require(PanesStateDelta.diff(from: s1, to: s1))
        if case let .delta(base, rev, upserted, removed, sidebar, order) = unchanged {
            #expect(base == s1.revision)
            #expect(rev == s1.revision)
            #expect(upserted.isEmpty)
            #expect(removed.isEmpty)
            #expect(sidebar == nil)
            #expect(order == nil)
        } else {
            Issue.record("Expected delta for unchanged snapshot")
        }
        #expect(PanesStateDelta.apply(unchanged, to: s1) == s1)

        // 2. Single-worktree title/busy update touches ONLY that 1 worktree and omits sidebar/order.
        let s2 = PanesStateV3Snapshot.make(worktrees: [row("main"), row("feat-1", title: "swift test", busy: true), row("feat-2")], sidebar: sidebarA)
        let tickDelta = try #require(PanesStateDelta.diff(from: s1, to: s2))
        if case let .delta(base, rev, upserted, removed, sidebar, order) = tickDelta {
            #expect(base == s1.revision)
            #expect(rev == s2.revision)
            #expect(upserted.map(\.path) == ["/repo/feat-1"])
            #expect(removed.isEmpty)
            #expect(sidebar == nil)
            #expect(order == nil)
        } else {
            Issue.record("Expected single-worktree delta")
        }
        #expect(PanesStateDelta.apply(tickDelta, to: s1) == s2)

        // 3. Removal + addition + reorder converge identically.
        let sidebarB = SidebarSnapshot(projects: [
            SidebarProject(id: "dev:repo", repositoryID: "/repo", name: "repo-renamed")
        ])
        let s3 = PanesStateV3Snapshot.make(worktrees: [row("feat-3"), row("main"), row("feat-1", title: "swift test", busy: true)], sidebar: sidebarB)
        let complexDelta = try #require(PanesStateDelta.diff(from: s2, to: s3))
        if case let .delta(_, _, upserted, removed, sidebar, order) = complexDelta {
            #expect(upserted.map(\.path) == ["/repo/feat-3"])
            #expect(removed == ["/repo/feat-2"])
            #expect(sidebar == sidebarB)
            #expect(order == ["/repo/feat-3", "/repo/main", "/repo/feat-1"])
        } else {
            Issue.record("Expected complex delta")
        }
        #expect(PanesStateDelta.apply(complexDelta, to: s2) == s3)

        // 4. Mismatched baseRevision is rejected.
        #expect(PanesStateDelta.apply(complexDelta, to: s1) == nil)

        // 5. All v3 PanesStateMessage cases round-trip through JSON.
        let messages: [PanesStateMessage] = [
            .hello(lastRevision: s1.revision, directDeviceIDs: [RemoteDeviceID(value: "mac-b")]),
            .snapshot(s1.worktrees, sidebar: s1.sidebar, revision: s1.revision),
            unchanged,
            tickDelta,
            complexDelta,
            .resyncRequired,
        ]
        for msg in messages {
            let encoded = try JSONEncoder.shared.encode(msg)
            let decoded = try JSONDecoder.shared.decode(PanesStateMessage.self, from: encoded)
            #expect(decoded == msg)
        }

        // 6. WorktreeDetailResult round-trips through WorktreeManagementResponse.
        let results: [WorktreeDetailResult] = [
            .empty,
            .unchanged(revision: "abc123"),
            .detail(WorktreeDetail(revision: "abc123", creationProgressOutput: "ok")),
        ]
        for result in results {
            let resp = WorktreeManagementResponse.worktreeDetail(result)
            let data = try JSONEncoder.shared.encode(resp)
            #expect(try JSONDecoder.shared.decode(WorktreeManagementResponse.self, from: data) == resp)
        }
    }

    @Test("@spec REMOTE-37.3: When a panes-state-v3 client advertises directly-connected directDeviceIDs, RemoteRelayExclusion shall omit relayed worktrees and projects owned by those devices while preserving local relayDepth-zero rows and non-direct relayed origins.")
    func directPeerRelayExclusion() {
        let localID = RemoteDeviceID(value: "mac-a")
        let directPeerID = RemoteDeviceID(value: "mac-b")
        let indirectPeerID = RemoteDeviceID(value: "linux-c")

        let localRow = WorktreePanes(
            path: "/local/wt", displayName: "wt", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: WorktreeOrigin(deviceID: localID, deviceLabel: "Mac A", relayDepth: 0)
        )
        let directRelayedRow = WorktreePanes(
            path: "relay-worktree-b", displayName: "b-wt", repoDisplayName: "repo-b", displayBranch: "main",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: WorktreeOrigin(deviceID: directPeerID, deviceLabel: "Mac B", relayDepth: 1)
        )
        let indirectRelayedRow = WorktreePanes(
            path: "relay-worktree-c", displayName: "c-wt", repoDisplayName: "repo-c", displayBranch: "main",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: WorktreeOrigin(deviceID: indirectPeerID, deviceLabel: "Linux C", relayDepth: 1)
        )

        let sidebar = SidebarSnapshot(projects: [
            SidebarProject(id: "a:1", repositoryID: "/local", name: "Local", owner: WorktreeOrigin(deviceID: localID, deviceLabel: "Mac A", relayDepth: 0)),
            SidebarProject(id: "b:1", repositoryID: "relay-repo-b", name: "Mac B Repo", owner: WorktreeOrigin(deviceID: directPeerID, deviceLabel: "Mac B", relayDepth: 1)),
            SidebarProject(id: "c:1", repositoryID: "relay-repo-c", name: "Linux C Repo", owner: WorktreeOrigin(deviceID: indirectPeerID, deviceLabel: "Linux C", relayDepth: 1)),
        ])

        // Even if the client includes localID in directDeviceIDs, local rows/projects must never be excluded.
        let filtered = RemoteRelayExclusion.filter(
            worktrees: [localRow, directRelayedRow, indirectRelayedRow],
            sidebar: sidebar,
            localDeviceID: localID,
            excludingDirectDeviceIDs: [localID, directPeerID]
        )

        #expect(filtered.worktrees.map(\.path) == ["/local/wt", "relay-worktree-c"])
        #expect(filtered.sidebar?.projects.map(\.id) == ["a:1", "c:1"])
    }
}
