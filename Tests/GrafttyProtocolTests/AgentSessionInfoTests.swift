import Foundation
import Testing
@testable import GrafttyProtocol

struct AgentSessionInfoTests {
    @Test func cloudChatsAreOptionalAndHaveNoTerminal() throws {
        var row = WorktreePanes(path: "/repo", displayName: "main", repoDisplayName: "Demo",
            displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil)
        let legacy = try JSONEncoder().encode(row)
        #expect(!String(decoding: legacy, as: UTF8.self).contains("cloudSessions"))
        #expect(try JSONDecoder().decode(WorktreePanes.self, from: legacy).cloudSessions == nil)
        row.cloudSessions = [CloudSessionInfo(id: "cloud-1", name: "Review", connection: "Engineering",
                                             memory: ["Team · Read only"])]
        let decoded = try JSONDecoder().decode(WorktreePanes.self, from: JSONEncoder().encode(row))
        #expect(decoded.cloudSessions == row.cloudSessions)
        #expect(decoded.with().cloudSessions == row.cloudSessions)
        #expect(decoded.agents == nil)
        #expect(decoded.layout == nil)
    }

    @Test("@spec AGENT-6.106: When publishing agent state, the application shall distinguish provider observation and interrupted outcomes from assignment waiting and viewer disconnection while decoding older metadata.")
    func observationAndOutcomeAreAdditive() throws {
        let legacy = Data(#"{"id":"agent","name":"Review","provider":"codex","status":"waiting"}"#.utf8)
        let old = try JSONDecoder().decode(AgentSessionInfo.self, from: legacy)
        #expect(old.processObservation == nil)
        #expect(AgentAssignmentStatus(agent: old, needsInput: false) == .waiting)
        let agent = AgentSessionInfo(id: "agent", name: "Review", provider: "codex", status: "running", sessionName: "session",
            failure: "Provider exited", processObservation: .exited, outcome: "interrupted", resultCount: 8, resultsAreSummaries: true)
        let restored = try JSONDecoder().decode(AgentSessionInfo.self, from: JSONEncoder().encode(agent))
        #expect(restored == agent)
        #expect(AgentAssignmentStatus(agent: restored, needsInput: true) == .exited)
        #expect(AgentAssignmentStatus(status: "interrupted") == .interrupted)
    }
    @Test func anAgentFromAHostWithoutRolesOrStartersStillDecodes() throws {
        let legacy = Data(#"{"id":"agent","name":"Review","provider":"codex","status":"running","sessionName":"s"}"#.utf8)
        let old = try JSONDecoder().decode(AgentSessionInfo.self, from: legacy)
        #expect(old.parentAgentID == nil && old.role == nil && old.previousRoles == nil && old.startedBy == nil && old.finishedAt == nil)
        var agent = old
        agent.parentAgentID = "lead"; agent.role = "Reviews the pull request"; agent.startedBy = "Lead"
        agent.finishedAt = Date(timeIntervalSinceReferenceDate: 500)
        #expect(try JSONDecoder().decode(AgentSessionInfo.self, from: JSONEncoder().encode(agent)) == agent)
    }

    @Test func recordedStatusIsTypedAndIgnoresProcessObservation() {
        func agent(_ status: String, completion: String? = nil) -> AgentSessionInfo {
            .init(id: "agent", name: "Review", provider: "codex", status: status, sessionName: nil,
                  completionID: completion, processObservation: .exited)
        }
        #expect(agent("awaiting-cleanup").recordedStatus == .awaitingCleanup)
        #expect(agent("running").recordedStatus == .running)
        #expect(AgentAssignmentStatus(agent: agent("running"), needsInput: false) == .exited)
        #expect(agent("status-from-a-newer-host").recordedStatus == .unknown)
        #expect(agent("closed").isCompleted)
        #expect(agent("running", completion: "done").isCompleted)
        #expect(!agent("running").isCompleted)
    }
    @Test("@spec LAYOUT-2.165: When publishing agent metadata, the application shall retain every session in the legacy pane inventory so older clients can still reach inactive tabs and drawer terminals.")
    func additiveMetadataRetainsLegacyInventory() throws {
        let row = WorktreePanes(path: "/repo", displayName: "main", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "session", title: "Agent", attentionText: nil, isBusy: false, attentionSource: nil),
            agents: [.init(id: "codex-123456789abc", name: "Review", provider: "codex", status: "running", sessionName: "session")])
        let restored = try JSONDecoder().decode(WorktreePanes.self, from: JSONEncoder().encode(row))
        #expect(restored.layout?.leaves.map(\.sessionName) == ["session"])
        #expect(restored.agents == row.agents)
        #expect(row.with(path: "/relay/repo").agents == row.agents)
        let old = Data(#"{"path":"/old","displayName":"main","repoDisplayName":"repo"}"#.utf8)
        #expect(try JSONDecoder().decode(WorktreePanes.self, from: old).agents == nil)
    }
    @Test func chatIsOfferedOnlyForARunningTabTheHostSaysItCanShow() throws {
        let legacy = Data(#"{"id":"agent","name":"Review","provider":"codex","status":"running","sessionName":"s1"}"#.utf8)
        #expect(try JSONDecoder().decode(AgentSessionInfo.self, from: legacy).chatAvailable == nil)

        let offered = AgentSessionInfo(id: "a1", name: "Codex", provider: "codex", status: "running", sessionName: "s1",
                                       chatAvailable: true)
        #expect(try JSONDecoder().decode(AgentSessionInfo.self, from: JSONEncoder().encode(offered)) == offered)
        let finished = AgentSessionInfo(id: "a2", name: "Codex", provider: "codex", status: "closed", sessionName: nil,
                                        retainedSessionName: "s2", chatAvailable: true)
        let other = AgentSessionInfo(id: "a3", name: "Claude", provider: "claude", status: "running", sessionName: "s3")
        let row = WorktreePanes(path: "/repo", displayName: "main", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            agents: [offered, finished, other])
        #expect(row.chatAgent(session: "s1") == offered)
        #expect(row.chatAgent(session: "s2") == nil)
        #expect(row.chatAgent(session: "s3") == nil)
        #expect(row.chatAgent(session: "missing") == nil)
    }
    @Test("@spec LAYOUT-2.167: When an agent resumes after completion, the application shall retain earlier assignment results in Context metadata.")
    func retainsPreviousResults() throws {
        let agent = AgentSessionInfo(id: "agent", name: "Review", provider: "codex", status: "running", sessionName: "session",
            previousResults: ["Reviewed the first assignment"])
        let restored = try JSONDecoder().decode(AgentSessionInfo.self, from: JSONEncoder().encode(agent))
        #expect(restored.previousResults == ["Reviewed the first assignment"])
        #expect(restored.result == nil)
    }

}

@Suite struct PrimaryAgentIDTests {
    private func panes(_ agents: [AgentSessionInfo]) -> WorktreePanes {
        WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Repo", displayBranch: "wt", state: .running,
                      isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil, agents: agents)
    }

    @Test func theHostsPrimaryWinsOverAnEarlierTopLevelAgent() {
        var added = AgentSessionInfo(id: "added", name: "Agent 6", provider: "antigravity", status: "running", sessionName: "a")
        added.isPrimary = false
        var lead = AgentSessionInfo(id: "lead", name: "Lead", provider: "claude", status: "running", sessionName: "b")
        lead.isPrimary = true
        #expect(panes([added, lead]).primaryAgentID == "lead")
    }

    @Test func anOlderHostFallsBackToTheFirstTopLevelAgent() {
        let first = AgentSessionInfo(id: "first", name: "A", provider: "claude", status: "running", sessionName: "a")
        let second = AgentSessionInfo(id: "second", name: "B", provider: "codex", status: "running", sessionName: "b")
        #expect(panes([first, second]).primaryAgentID == "first")
    }
}

@Suite struct AgentTextPreviewTests {
    @Test func prefixRespectsUTF8ScalarBoundariesAndLimits() {
        #expect(AgentTextPreview.prefix("hello", bytes: 256) == "hello")
        #expect(AgentTextPreview.prefix("hello", bytes: 5) == "hello")
        #expect(AgentTextPreview.prefix("hello", bytes: 0) == "")
        #expect(AgentTextPreview.prefix("hello", bytes: -5) == "")
        #expect(AgentTextPreview.prefix("a🌍b", bytes: 1) == "a")
        #expect(AgentTextPreview.prefix("a🌍b", bytes: 4) == "a")
        #expect(AgentTextPreview.prefix("a🌍b", bytes: 5) == "a🌍")
        #expect(AgentTextPreview.prefix("a🌍b", bytes: 6) == "a🌍b")
        #expect(AgentTextPreview.prefix("🌍", bytes: 3) == "")
    }
}
