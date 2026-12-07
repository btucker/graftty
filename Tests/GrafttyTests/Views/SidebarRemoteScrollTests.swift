import AppKit
import GrafttyTestSupport
import CryptoKit
import SwiftUI
import Testing
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient
@testable import Graftty

@MainActor
private final class RemoteScrollHarness: ObservableObject {
    @Published var expansion = RemoteSidebarExpansion()
    @Published var heights: [String: CGFloat] = [:]
    let model: RemoteMacsModel
    let remote: RemoteMac
    let directory: URL
    var rows: [WorktreePanes]

    init(metadata: Bool) throws {
        directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = RemoteMacStore(storeURL: directory.appendingPathComponent("remotes.json"))
        remote = RemoteMac(id: .init(value: UUID().uuidString), label: "Test Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x22, count: 32)),
            lastKnownBaseURL: nil, addedAt: Date())
        try store.add(remote)
        model = RemoteMacsModel(store: store)
        let projectID = remote.id.value + ":repo"
        rows = (0..<8).map { index in
            WorktreePanes(path: "/remote/row-\(index)", displayName: "Row \(index)", repoDisplayName: "Remote repo",
                repositoryID: "repo", displayBranch: "row-\(index)", state: .closed, isMainCheckout: index == 0,
                prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                sidebar: metadata ? .init(id: "row-\(index)", projectID: projectID, isPinned: index < 3) : nil)
        }
    }
}

private struct RemoteScrollRegions: View {
    @ObservedObject var harness: RemoteScrollHarness
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section(.pinned).fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { harness.heights["pinned"] = $0 }
            section(.tasks).fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { harness.heights["tasks"] = $0 }
            Spacer(minLength: 0)
        }
    }
    private func section(_ section: GrafttyCommandUI.SidebarWorktreeSection) -> some View {
        RemoteMacsSection(model: harness.model, expansion: $harness.expansion,
            worktreePanesByRemote: [RemoteMacIdentity(harness.remote): harness.rows], selectedRemoteIdentity: nil,
            theme: .fallback, onSelectRemoteMac: { _ in }, onAddRemoteMac: {}, section: section)
    }
}

@Suite("Remote sidebar scroll regions", .serialized)
@MainActor
struct SidebarRemoteScrollTests {
    @Test("@spec CONTEXT-8: While a local or remote Mac worktree has an acknowledged brief, the application shall retain its context and completed result, showing nothing beyond the completed result beneath its compact sidebar heading.", arguments: [false, true])
    func retainedBriefKeepsSidebarHeadingCompact(hasContext: Bool) async throws {
        let harness = try RemoteScrollHarness(metadata: true)
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        await harness.model.loadSavedRemotes()
        let summary = "Retained description of the work being done here, with enough detail to wrap if rendered in a narrow sidebar."
        let recap = AttentionRecap(title: "Stable purpose", context: hasContext ? summary : nil,
                                   completed: hasContext ? "Current progress" : summary, next: "Review")
        let brief = WorktreeBrief(recap: recap, at: Date())
        func row(brief: WorktreeBrief?) -> WorktreePanes {
            .init(path: "/remote/work", displayName: "work", repoDisplayName: "Remote repo",
                  repositoryID: "repo", displayBranch: "work", state: .closed, isMainCheckout: false,
                  prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                  sidebar: .init(id: "work", projectID: harness.remote.id.value + ":repo", brief: brief))
        }
        func remoteHeight(brief: WorktreeBrief?) -> CGFloat {
            let hosted = NSHostingController(rootView: RemoteMacsSection(model: harness.model, expansion: .constant(.init()),
                worktreePanesByRemote: [RemoteMacIdentity(harness.remote): [row(brief: brief)]], selectedRemoteIdentity: nil,
                theme: .fallback, onSelectRemoteMac: { _ in }, onAddRemoteMac: {},
                showsMacHierarchy: false, showsRepositoryHeaders: false))
            return hosted.sizeThatFits(in: CGSize(width: 240, height: 1000)).height
        }
        let remoteContext = SidebarWorktreeContext(worktree: row(brief: brief))
        #expect(remoteContext.brief == brief)
        #expect(remoteContext.pending.isEmpty)
        #expect(remoteContext.matches(query: summary))
        let withoutContext = WorktreeBrief(recap: AttentionRecap(title: recap.title, completed: recap.completed, next: recap.next), at: Date())
        #expect(remoteHeight(brief: brief) == remoteHeight(brief: withoutContext), "Retained context does not expand the remote heading")
        var local = WorktreeEntry(path: "/local/work", branch: "work")
        func localHeight(_ entry: WorktreeEntry) -> CGFloat {
            let hosted = NSHostingController(rootView: WorktreeRow(entry: entry, isActive: false, displayName: "work",
                isMainCheckout: false, theme: .fallback, stats: nil, baseRef: nil, prBadge: nil))
            return hosted.sizeThatFits(in: CGSize(width: 240, height: 1000)).height
        }
        let emptyHeight = localHeight(local)
        local.recordAgentStop(.init(agentName: "Codex", stoppedAt: Date(), recap: recap))
        let savedBrief = try #require(local.brief)
        local.acknowledgeAttention()
        #expect(local.brief == savedBrief)
        #expect(local.brief?.context == recap.context)
        #expect(local.brief?.completed == recap.completed)
        #expect(localHeight(local) == emptyHeight, "Acknowledged context does not expand the local heading")
    }

    @Test(arguments: [false, true])
    func remoteHierarchySharesExpansionAcrossRegions(repository: Bool) async throws {
        let harness = try RemoteScrollHarness(metadata: true)
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        await harness.model.loadSavedRemotes()
        let hosted = NSHostingView(rootView: RemoteScrollRegions(harness: harness))
        let window = UnanimatedTestWindow(contentRect: CGRect(x: -10000, y: -10000, width: 320, height: 700),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosted
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await settle(hosted)
        let before = harness.heights
        if repository {
            harness.expansion.collapsedRepositories.insert(.init(identity: RemoteMacIdentity(harness.remote), id: "repo"))
        } else {
            harness.expansion.collapsedMacs.insert(RemoteMacIdentity(harness.remote))
        }
        try await settle(hosted)
        #expect(try #require(harness.heights["pinned"]) < #require(before["pinned"]))
        #expect(try #require(harness.heights["tasks"]) < #require(before["tasks"]))
    }

    @Test(arguments: [false, true], [false, true])
    func hostsWithoutPinMetadataDoNotOccupyPinnedRegion(disconnected: Bool, hierarchy: Bool) async throws {
        let harness = try RemoteScrollHarness(metadata: false)
        defer { try? FileManager.default.removeItem(at: harness.directory) }
        if disconnected { harness.rows = [] }
        await harness.model.loadSavedRemotes()
        let host = NSHostingController(rootView: RemoteMacsSection(model: harness.model, expansion: .constant(.init()),
            worktreePanesByRemote: [RemoteMacIdentity(harness.remote): harness.rows], selectedRemoteIdentity: nil,
            theme: .fallback, onSelectRemoteMac: { _ in }, onAddRemoteMac: {}, showsMacHierarchy: hierarchy,
            showsRepositoryHeaders: true, section: .pinned))
        #expect(host.sizeThatFits(in: CGSize(width: 320, height: 1000)).height == 0)
    }

    private func settle<V: View>(_ hosted: NSHostingView<V>) async throws {
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(100))
            hosted.layoutSubtreeIfNeeded()
        }
    }
}
