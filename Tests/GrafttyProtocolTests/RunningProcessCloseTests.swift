import Foundation
import Testing
@testable import GrafttyProtocol

@MainActor
@Suite("@spec REMOTE-24.25: When a viewer closes a remote pane, it shall ask the host to refuse if the pane is running something, and shall close the pane after the user confirms; hosts and viewers without this support shall close as before.")
struct RunningProcessCloseTests {
    @Test func theFlagIsOptionalOnTheWire() throws {
        let guarded = PaneControlRequest.close(target: "s", confirmIfRunning: true)
        let data = try JSONEncoder().encode(guarded)
        #expect(try JSONDecoder().decode(PaneControlRequest.self, from: data) == guarded)
        let plain = try JSONEncoder().encode(PaneControlRequest.close(target: "s"))
        #expect(!String(decoding: plain, as: UTF8.self).contains("confirmIfRunning"))
        let old = Data(#"{"type":"close","target":"s"}"#.utf8)
        #expect(try JSONDecoder().decode(PaneControlRequest.self, from: old) == .close(target: "s"))
    }

    @Test func aRefusedCloseAsksThenResends() async {
        let queue = RemotePaneMutationQueue<String>()
        let key = RemotePaneMutationQueue<String>.Key(hostID: "a", worktreePath: "/work")
        var requests: [PaneControlRequest] = []
        var asked: String?, closed = false, failed = false
        let send: RemotePaneMutationQueue<String>.Send = {
            requests.append($0)
            return requests.count == 1 ? .error(code: PaneControlResponse.runningProcessCode, message: "node is running.") : .ok
        }
        let receive: RemotePaneMutationQueue<String>.Receive = {
            switch $0 {
            case .confirmClose(let session, let message): asked = "\(session): \(message)"
            case .closed: closed = true
            case .error: failed = true
            default: break
            }
        }
        queue.enqueue(.close, for: key, target: "pane", sessions: ["pane"], send: send, receive: receive)
        for _ in 0..<50 where asked == nil && !failed { await Task.yield() }
        #expect(asked == "pane: node is running.")
        #expect(!failed)
        #expect(queue.removedSessions(for: key).isEmpty)
        queue.enqueue(.closeConfirmed, for: key, target: "pane", sessions: ["pane"], send: send, receive: receive)
        for _ in 0..<50 where !closed { await Task.yield() }
        #expect(closed)
        #expect(requests == [.close(target: "pane", confirmIfRunning: true), .close(target: "pane")])
    }

    @Test("A confirmed close never moves to the pane that replaced its target", arguments: [true, false])
    func aConfirmedCloseEndsOnlyItsOwnPane(queuedBehindFirstClose: Bool) async {
        let queue = RemotePaneMutationQueue<String>()
        let key = RemotePaneMutationQueue<String>.Key(hostID: "a", worktreePath: "/work")
        var requests: [PaneControlRequest] = []
        var reply: CheckedContinuation<PaneControlResponse, Never>?
        let send: RemotePaneMutationQueue<String>.Send = {
            requests.append($0)
            guard requests.count == 1 else { return .ok }
            return await withCheckedContinuation { reply = $0 }
        }
        // This is a repeat of a refused close. It succeeds because the process ended while the dialog was open.
        queue.enqueue(.close, for: key, target: "a", sessions: ["a", "b"], send: send, receive: { _ in })
        for _ in 0..<50 where reply == nil { await Task.yield() }
        if queuedBehindFirstClose {
            queue.enqueue(.closeConfirmed, for: key, target: "a", sessions: ["a", "b"], followingFocus: false, send: send, receive: { _ in })
        }
        reply?.resume(returning: .ok)
        for _ in 0..<50 where queue.removedSessions(for: key).isEmpty { await Task.yield() }
        #expect(queue.removedSessions(for: key) == ["a"])
        if !queuedBehindFirstClose {
            queue.enqueue(.closeConfirmed, for: key, target: "a", sessions: ["a", "b"], followingFocus: false, send: send, receive: { _ in })
        }
        for _ in 0..<50 { await Task.yield() }
        #expect(requests == [.close(target: "a", confirmIfRunning: true)])
        #expect(queue.removedSessions(for: key) == ["a"])
    }
}
