import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("@spec CONTEXT-114: While a worktree has reported revisions newer than where the user left on this device, the Purpose block shall show them under the label Since you've been gone, revisions before extensions, each with its author.")
struct SinceYouveBeenGoneTests {
    private static let since = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private static func agent(_ name: String, _ revisions: [(ContextRevision, TimeInterval)]) -> AgentSessionInfo {
        var agent = AgentSessionInfo(id: name, name: name, provider: "claude", status: "running", sessionName: name)
        agent.revisions = revisions.map { revision, offset in
            ReportedRevision(receiptID: nil, timestamp: since.timeIntervalSinceReferenceDate + offset, revision: revision)
        }
        return agent
    }

    private static let agents = [
        agent("lead", [
            (ContextRevision(kind: .extend, subject: "Scope", now: "Also iPad"), 10),
            (ContextRevision(kind: .revise, subject: "Storage", now: "SQLite", was: "JSON"), 20),
            (ContextRevision(kind: .revise, subject: "Old", now: "before", was: "older"), -30),
        ]),
        agent("review", [
            (ContextRevision(kind: .revise, subject: "Port", now: "8080", was: "3000"), 40),
            (ContextRevision(kind: .extend, subject: "Tests", now: "Add snapshot", was: nil), 50),
        ]),
    ]

    @Test func nothingWithoutWhereTheUserLeft() {
        #expect(SinceYouveBeenGone.entries(agents: Self.agents, since: nil).isEmpty)
    }

    @Test func excludesEntriesFromBeforeTheUserLeft() {
        let subjects = SinceYouveBeenGone.entries(agents: Self.agents, since: Self.since).map(\.subject)
        #expect(!subjects.contains("Old"))
        #expect(subjects.count == 4)
    }

    @Test func revisionsFirstThenExtensionsEachNewestFirst() {
        let entries = SinceYouveBeenGone.entries(agents: Self.agents, since: Self.since)
        #expect(entries.map(\.subject) == ["Port", "Storage", "Tests", "Scope"])
        #expect(entries.map(\.kind) == [.revise, .revise, .extend, .extend])
    }

    @Test func eachEntryCarriesItsAuthorAndPreviousValue() {
        let entries = SinceYouveBeenGone.entries(agents: Self.agents, since: Self.since)
        #expect(entries.map(\.author) == ["review", "lead", "review", "lead"])
        #expect(entries.first?.was == "3000")
        #expect(entries.first?.now == "8080")
        #expect(entries.first?.timestamp == Self.since.addingTimeInterval(40))
    }

    @Test func labelNamesWhenTheUserLeft() {
        let label = SinceYouveBeenGone.label(since: Self.since, now: Self.since.addingTimeInterval(7200),
                                             locale: Locale(identifier: "en_US_POSIX"))
        #expect(label.hasPrefix("Since you've been gone · "))
        #expect(label.contains("2"))
    }

    @Test func lineageNamesThePrimaryAgentsLauncherAndChain() {
        var lead = AgentSessionInfo(id: "lead", name: "lead", provider: "claude", status: "running", sessionName: "lead")
        lead.isPrimary = true
        lead.launchSource = AgentLaunchSource(launcherName: "planner", launcherWorktreePath: "/repo/main", launcherWorktreeName: "main",
            launchedAt: Self.since, viaChain: [.init(name: "triage", worktreeName: "inbox"), .init(name: "scout", worktreeName: "main")])
        var helper = AgentSessionInfo(id: "helper", name: "helper", provider: "claude", status: "running", sessionName: "helper")
        helper.launchSource = AgentLaunchSource(launcherName: "lead", launcherWorktreePath: "/repo/feature", launcherWorktreeName: "feature",
            launchedAt: Self.since)
        #expect(WorktreePurposeBlock.lineage(agents: [helper, lead]) == "Started by planner from main via triage → scout")

        lead.launchSource = AgentLaunchSource(launcherName: "planner", launcherWorktreePath: "/repo/main", launcherWorktreeName: "main",
            launchedAt: Self.since, viaChain: [])
        #expect(WorktreePurposeBlock.lineage(agents: [lead]) == "Started by planner from main")
        #expect(WorktreePurposeBlock.lineage(agents: [helper]) == nil)
    }
}
