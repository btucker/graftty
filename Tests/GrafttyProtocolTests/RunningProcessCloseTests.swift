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
}
