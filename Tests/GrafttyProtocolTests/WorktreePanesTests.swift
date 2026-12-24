import Foundation
import SwiftUI
import Testing
@testable import GrafttyProtocol

@Suite("WorktreePanes wire payload")
struct WorktreePanesTests {

    @Test("""
    @spec REMOTE-13.21: Remote worktree snapshots shall preserve the source \
    of worktree-scoped attention so direct and relayed rows and macOS \
    notifications retain agent-stop versus user-notify semantics.
    """)
    func fullPayloadRoundTrips() throws {
        let worktreeAttentionTimestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let paneAttentionTimestamp = Date(timeIntervalSince1970: 1_700_000_001)
        let original = WorktreePanes(
            path: "/repo/.worktrees/feat",
            displayName: "feat",
            repoDisplayName: "repo",
            displayBranch: "feature/login",
            state: .running,
            isMainCheckout: false,
            prBadge: PRBadge(
                number: 42,
                state: .open,
                checks: .success,
                mergeable: .conflicting,
                url: URL(string: "https://github.com/btucker/graftty/pull/42")!
            ),
            stats: WorktreeWireStats(
                ahead: 3,
                behind: 1,
                hasUncommittedChanges: true,
                baseRef: "origin/main"
            ),
            attentionText: "tests failed",
            attentionSource: .agentStop,
            attentionTimestamp: worktreeAttentionTimestamp,
            layout: .split(
                direction: .horizontal,
                ratio: 0.5,
                left: .leaf(sessionName: "L", title: "left", attentionText: nil, isBusy: false, attentionSource: nil),
                right: .leaf(
                    sessionName: "R",
                    title: "right",
                    attentionText: "build broken",
                    isBusy: false,
                    attentionSource: .userNotify,
                    attentionTimestamp: paneAttentionTimestamp
                )
            )
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(WorktreePanes.self, from: data)
        #expect(decoded == original)
    }

    @Test("""
    @spec IOS-4.16: When the mobile client decodes a `WorktreePanes` payload from a server that predates the sidebar-mirror fields (state, branch, isMainCheckout, prBadge, stats, attentionText), the application shall fall back to safe defaults — empty branch, `.running` state, no PR badge, no stats, no attention — rather than fail decoding, so a version mismatch in either direction keeps the mobile picker functional.
    """)
    func legacyPayloadDecodesWithDefaults() throws {
        let legacyJSON = """
        {
          "path": "/repo/.worktrees/old",
          "displayName": "old",
          "repoDisplayName": "repo",
          "layout": null
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(WorktreePanes.self, from: legacyJSON)
        #expect(decoded.path == "/repo/.worktrees/old")
        #expect(decoded.displayName == "old")
        #expect(decoded.displayBranch == "")
        // Default to .running because legacy servers only ever sent
        // running worktrees; a renderer that branches on state will
        // pick the most-frequent path.
        #expect(decoded.state == .running)
        #expect(decoded.isMainCheckout == false)
        #expect(decoded.prBadge == nil)
        #expect(decoded.stats == nil)
        #expect(decoded.attentionText == nil)
        #expect(decoded.attentionSource == nil)
        #expect(decoded.attentionTimestamp == nil)
        #expect(decoded.layout == nil)
    }

    @Test
    func paneAttentionRoundTrips() throws {
        let leaf = PaneLayoutNode.leaf(sessionName: "s", title: "t", attentionText: "ping", isBusy: false, attentionSource: nil)
        let data = try JSONEncoder().encode(leaf)
        let decoded = try JSONDecoder().decode(PaneLayoutNode.self, from: data)
        #expect(decoded == leaf)
    }

    @Test
    func legacyLeafWithoutAttentionDecodesAsNil() throws {
        let legacy = """
        {"kind":"leaf","sessionName":"s","title":"t"}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(PaneLayoutNode.self, from: legacy)
        if case let .leaf(
            sessionName,
            title,
            attentionText,
            _,
            _,
            attentionTimestamp
        ) = decoded {
            #expect(sessionName == "s")
            #expect(title == "t")
            #expect(attentionText == nil)
            #expect(attentionTimestamp == nil)
        } else {
            Issue.record("expected leaf, got split")
        }
    }

    @Test("WorktreeWireState.hasOnDiskWorktree mirrors the Mac WorktreeState semantics: closed/running=true, stale/creating/deleting=false")
    func hasOnDiskWorktreeMirror() {
        // True only when the on-disk path corresponds to a real git
        // worktree the host can inspect.
        #expect(WorktreeWireState.closed.hasOnDiskWorktree == true)
        #expect(WorktreeWireState.running.hasOnDiskWorktree == true)
        // False for the three "no usable on-disk worktree" buckets,
        // matching `WorktreeState.hasOnDiskWorktree` server-side.
        #expect(WorktreeWireState.stale.hasOnDiskWorktree == false)
        #expect(WorktreeWireState.creating.hasOnDiskWorktree == false)
        #expect(WorktreeWireState.deleting.hasOnDiskWorktree == false)
    }

    @Test
    func busyLeafRoundTrips() throws {
        let leaf = PaneLayoutNode.leaf(
            sessionName: "s", title: "t", attentionText: nil, isBusy: true, attentionSource: nil)
        let data = try JSONEncoder().encode(leaf)
        let decoded = try JSONDecoder().decode(PaneLayoutNode.self, from: data)
        #expect(decoded == leaf)
        if case let .leaf(_, _, _, isBusy, _, _) = decoded {
            #expect(isBusy == true)
        } else {
            Issue.record("expected leaf")
        }
    }

    @Test
    func legacyLeafWithoutIsBusyDecodesAsFalse() throws {
        let legacy = #"{"kind":"leaf","sessionName":"s","title":"t"}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(PaneLayoutNode.self, from: legacy)
        if case let .leaf(_, _, _, isBusy, _, _) = decoded {
            #expect(isBusy == false)
        } else {
            Issue.record("expected leaf")
        }
    }

    @Test
    func leafWithAttentionSourceRoundTrips() throws {
        let leaf = PaneLayoutNode.leaf(
            sessionName: "s", title: "t", attentionText: "needs input",
            isBusy: false, attentionSource: .agentStop)
        let data = try JSONEncoder().encode(leaf)
        let decoded = try JSONDecoder().decode(PaneLayoutNode.self, from: data)
        #expect(decoded == leaf)
        if case let .leaf(_, _, _, _, attentionSource, _) = decoded {
            #expect(attentionSource == .agentStop)
        } else {
            Issue.record("expected leaf")
        }
    }

    @Test
    func legacyLeafWithoutAttentionSourceDecodesAsNil() throws {
        let legacy = #"{"kind":"leaf","sessionName":"s","title":"t"}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(PaneLayoutNode.self, from: legacy)
        if case let .leaf(_, _, _, _, attentionSource, attentionTimestamp) = decoded {
            #expect(attentionSource == nil)
            #expect(attentionTimestamp == nil)
        } else {
            Issue.record("expected leaf")
        }
    }

    @Test("""
@spec AGENT-2.1: While a pane has a live notify attention ping, the application shall render that ping in preference to any derived busy/idle status.
""")
    func pingSupersedesBusyStyle() {
        // A live capsule wins: the busy italic style is suppressed so the
        // capsule (rendered beside the title) is the unambiguous signal.
        #expect(PaneTitleBusyStyle.applies(isBusy: true, hasAttentionCapsule: true) == false)
        // No capsule: a busy session styles the title.
        #expect(PaneTitleBusyStyle.applies(isBusy: true, hasAttentionCapsule: false) == true)
        // Not busy: never styled, capsule or not.
        #expect(PaneTitleBusyStyle.applies(isBusy: false, hasAttentionCapsule: true) == false)
        #expect(PaneTitleBusyStyle.applies(isBusy: false, hasAttentionCapsule: false) == false)
    }

    @Test("""
@spec LAYOUT-2.31: The agent "needs input" attention (source .agentStop) shall render as a bare red `rectangle.and.pencil.and.ellipsis` SF Symbol (no pill) beside a red-colored pane title, with the text retained as the icon's accessibility label; user-notify and command-finished capsules shall render as text in a red pill.
""")
    func agentStopCapsuleIsIconOthersAreText() {
        #expect(AttentionCapsuleStyle.from(text: "Claude needs input", source: .agentStop)
            == .needsInput(label: "Claude needs input"))
        #expect(AttentionCapsuleStyle.from(text: "build broken", source: .userNotify) == .text("build broken"))
        #expect(AttentionCapsuleStyle.from(text: "✓", source: .commandFinished) == .text("✓"))
        #expect(AttentionCapsuleStyle.from(text: "x", source: nil) == .text("x"))
        #expect(AttentionCapsuleStyle.needsInputSymbol == "rectangle.and.pencil.and.ellipsis")
    }

    @Test
    func wireStatsIsEmptyAtParity() {
        #expect(
            WorktreeWireStats(ahead: 0, behind: 0, hasUncommittedChanges: false, baseRef: nil)
                .isEmpty
        )
        #expect(
            !WorktreeWireStats(ahead: 0, behind: 0, hasUncommittedChanges: true, baseRef: nil)
                .isEmpty
        )
    }

    @Test("Merge state is optional on the wire, so old and new hosts and clients keep decoding each other")
    func mergeInProgressIsOptionalOnTheWire() throws {
        let merging = WorktreeWireStats(ahead: 0, behind: 0, hasUncommittedChanges: false, baseRef: nil, mergeInProgress: true)
        #expect(!merging.isEmpty)
        #expect(try JSONDecoder().decode(WorktreeWireStats.self, from: JSONEncoder().encode(merging)) == merging)

        let oldHost = Data(#"{"ahead":0,"behind":0,"hasUncommittedChanges":false}"#.utf8)
        let decoded = try JSONDecoder().decode(WorktreeWireStats.self, from: oldHost)
        #expect(decoded.mergeInProgress == nil)
        #expect(decoded.isEmpty)
        #expect(!String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self).contains("mergeInProgress"))
    }

    @Test
    func withReplacesOnlyNamedFieldsAndKeepsTheRest() throws {
        let row = WorktreePanes(
            path: "/repo", displayName: "main", repoDisplayName: "Repo", repositoryID: "/repo",
            displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil,
            stats: WorktreeWireStats(ahead: 1, behind: 0, hasUncommittedChanges: true, baseRef: "origin/main"),
            attentionText: "hi", attentionSource: .agentStop, attentionTimestamp: Date(timeIntervalSinceReferenceDate: 3),
            layout: .leaf(sessionName: "s", title: "t", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: WorktreeOrigin(deviceID: RemoteDeviceID(value: "a"), deviceLabel: "A", relayDepth: 0),
            sidebar: SidebarWorktreeMetadata(id: "p:/repo", projectID: "p"),
            ports: [], portBindings: ["s": []])
        #expect(row.with() == row)
        let relayed = row.with(path: "alias", repositoryID: "repo-alias",
                               route: WorktreeRoute(repositoryID: "repo-alias", worktreeID: "alias"))
        #expect(relayed.path == "alias")
        #expect(relayed.repositoryID == "repo-alias")
        #expect(relayed.route == WorktreeRoute(repositoryID: "repo-alias", worktreeID: "alias"))
        let restored = WorktreePanes(
            path: row.path, displayName: relayed.displayName, repoDisplayName: relayed.repoDisplayName,
            repositoryID: row.repositoryID, displayBranch: relayed.displayBranch, state: relayed.state,
            isMainCheckout: relayed.isMainCheckout, prBadge: relayed.prBadge, stats: relayed.stats,
            attentionText: relayed.attentionText, attentionSource: relayed.attentionSource,
            attentionTimestamp: relayed.attentionTimestamp, layout: relayed.layout, origin: relayed.origin,
            sidebar: relayed.sidebar, ports: relayed.ports, portBindings: relayed.portBindings)
        #expect(restored == row)
    }
}
