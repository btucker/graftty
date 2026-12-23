import Testing
@testable import GrafttyProtocol

@MainActor
struct RemotePaneMutationQueueTests {
    private typealias Queue = RemotePaneMutationQueue<String>

    @Test("@spec IPAD-2.33: When iPad switches hosts, the application shall discard the previous host's pending pane commands and optimistic close projections.")
    func resetClearsCloseProjectionsForOneHost() async {
        let queue = Queue()
        let previous = Queue.Key(hostID: "a", worktreePath: "/work")
        let other = Queue.Key(hostID: "b", worktreePath: "/work")
        queue.enqueue(.close, for: previous, target: "pane", sessions: ["pane"]) { _ in .ok } receive: { _ in }
        queue.enqueue(.close, for: other, target: "pane", sessions: ["pane"]) { _ in .ok } receive: { _ in }
        await waitUntil { queue.removedSessions(for: previous) == ["pane"] && queue.removedSessions(for: other) == ["pane"] }

        queue.reset(for: previous.hostID)
        #expect(queue.removedSessions(for: previous).isEmpty)
        #expect(queue.removedSessions(for: other) == ["pane"])
        var reopened = false
        queue.enqueue(.split(.right), for: previous, target: "pane", sessions: ["pane"]) { _ in
            reopened = true
            return .splitCreated(sessionName: "new")
        } receive: { _ in }
        await waitUntil { reopened }
    }

    @Test("@spec REMOTE-13.20: When multiple mobile split commands complete, the application shall focus the newest split-created pane confirmed by the snapshot unless a newer explicit selection superseded it.", arguments: [false, true])
    func focusesNewestObservedSplitUnlessSelectionChanged(invalidateFocus: Bool) async {
        let queue = Queue()
        let work = Queue.Key(hostID: "a", worktreePath: "/work")
        var requests: [PaneControlRequest] = []
        var focused: [String] = []
        let send: Queue.Send = {
            requests.append($0)
            return .splitCreated(sessionName: requests.count == 1 ? "newer" : "newest")
        }
        let receive: Queue.Receive = { if case .focusCreatedPane(let session) = $0 { focused.append(session) } }
        queue.enqueue(.split(.right), for: work, target: "pane", sessions: ["pane"], send: send, receive: receive)
        queue.enqueue(.split(.down), for: work, target: "pane", sessions: ["pane"], send: send, receive: receive)
        await waitUntil { requests.count == 2 }
        if invalidateFocus { queue.invalidateFocus() }

        queue.reconcile(hostID: work.hostID, worktrees: [row(leaf("newest"))])
        queue.reconcile(hostID: work.hostID, worktrees: [row(.split(direction: .vertical, ratio: 0.5,
            left: leaf("newer"), right: leaf("newest")))])
        #expect(focused == (invalidateFocus ? [] : ["newest"]))
        #expect(requests == [.split(target: "pane", direction: .right), .split(target: "newer", direction: .down)])
    }

    @Test("@spec REMOTE-24.21: While a pane RPC occupies a host's control channel, the application shall queue other requests for that host and start their reply deadlines when dispatched.")
    func hostTransportSlotReleasesAfterLegacyReply() async {
        let queue = Queue()
        let first = Queue.Key(hostID: "a", worktreePath: "/first")
        let second = Queue.Key(hostID: "a", worktreePath: "/second")
        var firstReply: CheckedContinuation<PaneControlResponse, Never>?
        var sentSecond = false
        queue.enqueue(.split(.right), for: first, target: "pane", sessions: ["pane"]) { _ in
            await withCheckedContinuation { firstReply = $0 }
        } receive: { _ in }
        queue.enqueue(.close, for: second, target: "other", sessions: ["other"]) { _ in
            sentSecond = true
            return .ok
        } receive: { _ in }
        await waitUntil { firstReply != nil }
        #expect(!sentSecond)
        firstReply?.resume(returning: .ok)
        await waitUntil { sentSecond }
    }

    @Test("@spec REMOTE-24.22: If a remote close succeeds before the split-created target first appears in the feed, then the application shall exclude that target from an intermediate snapshot that still contains it.")
    func closeProjectionCoversAnUnseenSplitPane() async {
        let queue = Queue()
        let work = Queue.Key(hostID: "a", worktreePath: "/work")
        var closeAcknowledged = false
        queue.enqueue(.split(.right), for: work, target: "pane", sessions: ["pane"]) { _ in
            .splitCreated(sessionName: "new")
        } receive: { _ in }
        queue.enqueue(.close, for: work, target: "pane", sessions: ["pane"]) { request in
            #expect(request == .close(target: "new", confirmIfRunning: true))
            return .ok
        } receive: { if case .closed = $0 { closeAcknowledged = true } }
        await waitUntil { closeAcknowledged }
        queue.reconcile(hostID: work.hostID, worktrees: [row(leaf("pane"))])
        #expect(queue.removedSessions(for: work) == ["new"])
        queue.reconcile(hostID: work.hostID, worktrees: [row(.split(direction: .horizontal, ratio: 0.5,
            left: leaf("pane"), right: leaf("new")))])
        #expect(queue.removedSessions(for: work) == ["new"])
        queue.reconcile(hostID: work.hostID, worktrees: [row(leaf("pane"))])
        #expect(queue.removedSessions(for: work).isEmpty)
    }

    @Test("@spec REMOTE-24.23: If a close removes the focused pane before a split-created replacement appears in the feed, then the application shall offer that replacement when the snapshot confirms it.")
    func closeReplacementWaitsForItsSnapshot() async {
        let queue = Queue()
        let work = Queue.Key(hostID: "a", worktreePath: "/work")
        var remaining: [String]?
        var replacement: String?
        queue.enqueue(.split(.right), for: work, target: "pane", sessions: ["pane"]) { _ in
            .splitCreated(sessionName: "new")
        } receive: { _ in }
        queue.invalidateFocus()
        queue.enqueue(.close, for: work, target: "pane", sessions: ["pane"]) { request in
            #expect(request == .close(target: "pane", confirmIfRunning: true))
            return .ok
        } receive: { event in
            if case .closed(_, let projected) = event { remaining = projected }
            if case .focusCloseReplacement(let session) = event { replacement = session }
        }
        await waitUntil { remaining != nil }
        #expect(remaining == ["new"])
        #expect(replacement == nil)
        queue.reconcile(hostID: work.hostID, worktrees: [row(leaf("new"))])
        #expect(replacement == "new")
    }

    @Test func multipleClosesPreserveTheFirstReplacementIntent() async {
        let queue = Queue()
        let work = Queue.Key(hostID: "a", worktreePath: "/work")
        var numberOfSplits = 0
        let split: Queue.Send = { _ in
            numberOfSplits += 1
            return .splitCreated(sessionName: numberOfSplits == 1 ? "middle" : "last")
        }
        queue.enqueue(.split(.right), for: work, target: "pane", sessions: ["pane"], send: split, receive: { _ in })
        queue.enqueue(.split(.right), for: work, target: "pane", sessions: ["pane"], send: split, receive: { _ in })
        queue.invalidateFocus()
        var closed: [String] = []
        var firstReplacement: String?
        queue.enqueue(.close, for: work, target: "pane", sessions: ["pane"]) { _ in .ok } receive: {
            if case .closed(let session, _) = $0 { closed.append(session) }
            if case .focusCloseReplacement(let session) = $0 { firstReplacement = session }
        }
        queue.enqueue(.close, for: work, target: "pane", sessions: ["pane"]) { _ in .ok } receive: {
            if case .closed(let session, _) = $0 { closed.append(session) }
        }
        await waitUntil { closed.count == 2 }
        #expect(closed == ["pane", "middle"])
        queue.reconcile(hostID: work.hostID, worktrees: [row(leaf("last"))])
        #expect(firstReplacement == "last")
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<2_000 where !condition() { await Task.yield() }
        #expect(condition())
    }

    private func row(_ layout: PaneLayoutNode) -> WorktreePanes {
        .init(path: "/work", displayName: "work", repoDisplayName: "repo", displayBranch: "branch",
              state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: layout)
    }

    private func leaf(_ session: String) -> PaneLayoutNode {
        .leaf(sessionName: session, title: "", attentionText: nil, isBusy: false, attentionSource: nil)
    }
}
