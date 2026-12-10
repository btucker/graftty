import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("AgentChatResume")
struct AgentChatResumeTests {
    private func binding(_ id: String = "conv-1") -> AgentChatBinding {
        AgentChatBinding(agentID: "agent-1", assignmentID: "assign-1", conversationID: id)
    }

    private func item(_ id: String, text: String) -> AgentChatItem {
        AgentChatItem(id: id, turnID: nil, kind: .agent, text: text, isComplete: true)
    }

    @Test("""
    @spec AGENT-6.241: When a viewer reopens AgentChat with `sinceSequence` and `binding` matching an active host session whose update ring buffer still covers `sinceSequence`, the host shall reply with only missed updates rather than re-sending the full snapshot, and shall fall back to a full snapshot when the binding differs, the sequence was evicted, or the peer is older.
    """)
    func broadcasterResumesFromRingBufferAndFallsBackOnEvictionOrMismatch() {
        var broadcaster = AgentChatBroadcaster(binding: binding())
        broadcaster.emit(.item(item("m1", text: "first")))
        broadcaster.emit(.item(item("m2", text: "second")))

        // Initial full open obtains snapshot at sequence 2 + sessionToken.
        let (initial, _) = broadcaster.subscribe(features: [.terminalDraft])
        #expect(initial.sequence == 2)
        #expect(initial.items.count == 2)
        #expect(initial.sessionToken != nil)

        // Case 1: Reopen with 0 missed updates returns .resumed with empty delta.
        let zeroCursor = AgentChatResumeCursor(
            binding: initial.binding,
            sinceSequence: initial.sequence,
            sessionToken: initial.sessionToken
        )
        let zeroFeed = broadcaster.subscribe(features: [.terminalDraft], resume: zeroCursor)
        if case .resumed(let resumedBinding, let seq, let missed, _, _) = zeroFeed {
            #expect(resumedBinding == initial.binding)
            #expect(seq == 2)
            #expect(missed.isEmpty)
        } else {
            Issue.record("expected .resumed for zero-delta reopen")
        }

        // Case 2: Host emits 2 updates (plus a draft event) while viewer is on Terminal.
        broadcaster.emit(.item(item("m3", text: "third")))
        broadcaster.emit(.terminalDraft("draft text"))
        broadcaster.emit(.item(item("m4", text: "fourth")))
        broadcaster.emit(.terminalDraft("trailing draft"))

        // Viewer with .terminalDraft gets all 4 missed updates.
        let deltaFeed = broadcaster.subscribe(features: [.terminalDraft], resume: zeroCursor)
        if case .resumed(_, let seq, let missed, _, _) = deltaFeed {
            #expect(seq == 6)
            #expect(missed.map(\.sequence) == [3, 4, 5, 6])
        } else {
            Issue.record("expected .resumed with 4 missed updates")
        }

        // Viewer without .terminalDraft filters out draft events while still advancing sequence to 6.
        let noDraftFeed = broadcaster.subscribe(features: [], resume: zeroCursor)
        if case .resumed(_, let seq, let missed, _, _) = noDraftFeed {
            #expect(seq == 6)
            #expect(missed.map(\.sequence) == [3, 5])
        } else {
            Issue.record("expected .resumed filtered by features")
        }

        // Case 3: Binding mismatch falls back to full .attached snapshot.
        let wrongBinding = AgentChatResumeCursor(binding: binding("conv-other"), sinceSequence: 2, sessionToken: initial.sessionToken)
        if case .attached(let snap, _) = broadcaster.subscribe(features: [], resume: wrongBinding) {
            #expect(snap.sequence == 6)
            #expect(snap.items.count == 4)
        } else {
            Issue.record("expected full snapshot fallback on binding mismatch")
        }

        // Case 4: Session token mismatch or nil token falls back to full snapshot.
        let wrongToken = AgentChatResumeCursor(binding: initial.binding, sinceSequence: 2, sessionToken: "old-session")
        if case .attached(let snap, _) = broadcaster.subscribe(features: [], resume: wrongToken) {
            #expect(snap.sequence == 6)
        } else {
            Issue.record("expected full snapshot fallback on session token mismatch")
        }
        let nilToken = AgentChatResumeCursor(binding: initial.binding, sinceSequence: 2, sessionToken: nil)
        if case .attached(let snap, _) = broadcaster.subscribe(features: [], resume: nilToken) {
            #expect(snap.sequence == 6)
        } else {
            Issue.record("expected full snapshot fallback when session token is nil")
        }

        // Case 5: Ring buffer eviction falls back to full snapshot.
        for i in 0..<(AgentChatBroadcaster.historyRingLimit + 20) {
            broadcaster.emit(.textDelta(itemID: "stream", turnID: nil, kind: .agent, delta: "\(i)"))
        }
        if case .attached(let snap, _) = broadcaster.subscribe(features: [], resume: zeroCursor) {
            #expect(snap.sequence > AgentChatBroadcaster.historyRingLimit)
        } else {
            Issue.record("expected full snapshot fallback after ring buffer eviction")
        }
    }

    @Test("AgentChatClientMessage.open decodes legacy payloads omitting sinceSequence and binding")
    func openWireBackwardCompatibility() throws {
        let legacyJSON = #"{"open":{"worktreePath":"/repo","agentID":"a1","features":["terminalDraft"]}}"#
        let decoded = try JSONDecoder.shared.decode(AgentChatClientMessage.self, from: Data(legacyJSON.utf8))
        #expect(decoded == .open(worktreePath: "/repo", agentID: "a1", features: ["terminalDraft"], sinceSequence: nil, binding: nil, sessionToken: nil))

        let resumeMsg = AgentChatClientMessage.open(
            worktreePath: "/repo",
            agentID: "a1",
            features: ["terminalDraft"],
            sinceSequence: 42,
            binding: binding(),
            sessionToken: "tok-1"
        )
        let roundTrip = try JSONDecoder.shared.decode(AgentChatClientMessage.self, from: try JSONEncoder.shared.encode(resumeMsg))
        #expect(roundTrip == resumeMsg)
    }
}
