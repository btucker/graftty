#if os(macOS)
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

private let hour: TimeInterval = 3600
private let start = Date(timeIntervalSince1970: 1_760_000_000)

extension CloudAgentSession {
    static func fixture(_ id: String, title: String? = "Demo", status: Status = .idle, created: Date = start,
                        updated: Date? = nil, agentID: String? = "agent_1", agentName: String? = "Triage",
                        repositories: [String] = [], deployment: String? = nil) -> Self {
        .init(id: id, title: title, status: status, createdAt: created, updatedAt: updated ?? created,
              agentID: agentID, agentName: agentName, repositories: repositories, deploymentID: deployment)
    }
}

extension CloudAgentDeployment {
    static func fixture(_ id: String = "depl_1", name: String = "Nightly", isPaused: Bool = false, pausedByError: Bool = false,
                        isScheduled: Bool = true, nextRun: Date? = nil, lastRun: Date? = nil) -> Self {
        .init(id: id, name: name, agentID: "agent_1", isPaused: isPaused, pausedByError: pausedByError,
              isScheduled: isScheduled, nextRun: nextRun, lastRun: lastRun, repositories: ["https://github.com/example/app"])
    }
}

struct CloudAgentRecordTests {
    private let connection = UUID()

    private func fold(_ sessions: [CloudAgentSession], _ deployments: [CloudAgentDeployment]? = [],
                      failed: [CloudAgentFailedRun]? = [], full: Bool = true, previous: [CloudAgentRecord] = [],
                      phases: [String: CloudAgentPhase] = [:]) -> [CloudAgentRecord] {
        CloudAgentFolding.records(from: .init(sessions: sessions, deployments: deployments, failedRuns: failed),
                                  isFull: full, previous: previous, phases: phases, connectionID: connection)
    }

    private func runs(_ count: Int) -> [CloudAgentSession] {
        (0..<count).map { .fixture("sesn_\($0)", created: start + Double($0) * hour, deployment: "depl_1") }
    }

    @Test("@spec CLOUD-1.6: When several sessions come from one deployment, the Mac shall show one cloud agent for that deployment.")
    func foldsRuns() throws {
        let records = fold(runs(3) + [.fixture("sesn_solo")], [.fixture()])
        #expect(records.map(\.id) == ["depl_1", "sesn_solo"])
        let schedule = try #require(records.first)
        #expect(schedule.displayName == "Nightly")
        #expect(schedule.runs.map(\.id) == ["sesn_2", "sesn_1", "sesn_0"])
        #expect(schedule.lastActivity == start + 2 * hour)
        #expect(records.last?.kind == .session)
    }

    @Test func archivedDeploymentStillGroupsItsRuns() throws {
        let record = try #require(fold(runs(2)).first)
        #expect(record.id == "depl_1" && record.kind == .deployment(isScheduled: false))
        #expect(record.displayName == "Demo")
    }

    @Test func scheduleWithoutRunsIsFinishedAndDated() throws {
        let record = try #require(fold([], [.fixture(nextRun: start)]).first)
        #expect(record.runs.isEmpty && record.phase == .finished)
        #expect(record.nextRun == start && record.lastActivity == start)
    }

    @Test func keepsTheNewestRunsAndAnyWaitingForApproval() throws {
        let record = try #require(fold(runs(30), [.fixture()], phases: ["sesn_0": .needsApproval]).first)
        #expect(record.runs.count == 11)
        #expect(record.runs.first?.id == "sesn_29" && record.runs.last?.id == "sesn_0")
    }

    @Test("@spec CLOUD-1.7: While a scheduled deployment has no saved pin choice, the Mac shall pin it without adopting it.")
    func schedulesArePinned() throws {
        var schedule = try #require(fold([], [.fixture()]).first)
        #expect(schedule.isPinned && !schedule.preferences.isAdopted)
        schedule.preferences.isPinned = false
        #expect(!schedule.isPinned)
        #expect(fold(runs(1), [.fixture()], previous: [schedule]).first?.isPinned == false)
        #expect(fold([], [.fixture(isScheduled: false)]).first?.isPinned == false)
    }

    @Test("@spec CLOUD-1.8: When any run of a schedule waits for approval, the schedule shall need approval even if a newer run is working.")
    func olderApprovalWins() {
        let phases: [String: CloudAgentPhase] = ["sesn_0": .needsApproval, "sesn_1": .working]
        #expect(fold(runs(2), [.fixture()], phases: phases).first?.phase == .needsApproval)
        #expect(fold(runs(2), [.fixture()], phases: ["sesn_0": .finished, "sesn_1": .working]).first?.phase == .working)
    }

    @Test func anEndedRunNoLongerNeedsApproval() throws {
        // The phase was read before the run ended, and an ended run's events are never read again.
        let ended = (0..<12).map { index in
            CloudAgentSession.fixture("sesn_\(index)", status: .terminated, created: start + Double(index) * hour, deployment: "depl_1")
        }
        let record = try #require(fold(ended, [.fixture()], phases: ["sesn_0": .needsApproval, "sesn_11": .needsApproval]).first)
        #expect(record.phase == .ended)
        #expect(record.runs.count == 10)
    }

    @Test("@spec CLOUD-1.42: When a schedule is archived, the Mac shall stop reporting its pause, next run and problem.")
    func archivedSchedulesHaveNoProblem() throws {
        let failure = CloudAgentFailedRun(deploymentID: "depl_1", createdAt: start + 9 * hour, message: "No environment")
        let previous = fold(runs(1), [.fixture(isPaused: true, pausedByError: true, nextRun: start + 9 * hour)])
        #expect(previous.first?.problem != nil && previous.first?.isPaused == true)
        // Whether or not its runs are still listed, and even though its failed run still is.
        for sessions in [runs(1), []] {
            let record = try #require(fold(sessions, [], failed: [failure], previous: previous).first)
            #expect(record.problem == nil && !record.isPaused && record.nextRun == nil)
            #expect(record.displayName == "Nightly" && record.isPinned)
        }
    }

    @Test("@spec CLOUD-1.9: If a scheduled run fails to start or the provider pauses the schedule, then the schedule shall report the problem.")
    func reportsProblems() {
        func failure(_ offset: TimeInterval) -> [CloudAgentFailedRun] {
            [.init(deploymentID: "depl_1", createdAt: start + offset, message: "No environment")]
        }
        #expect(fold(runs(1), [.fixture()], failed: failure(hour)).first?.problem == "A run couldn’t start")
        #expect(fold(runs(1), [.fixture()], failed: failure(-hour)).first?.problem == nil)
        let paused = fold(runs(1), [.fixture(isPaused: true, pausedByError: true)])
        #expect(paused.first?.problem == "Schedule paused after an error")
        #expect(fold(runs(1), [.fixture(isPaused: true)]).first?.problem == nil)
        // An unreadable answer keeps what was known. A good one clears it.
        #expect(fold(runs(1), nil, failed: nil, previous: paused).first?.problem == "Schedule paused after an error")
        #expect(fold(runs(1), [.fixture()], previous: paused).first?.problem == nil)
    }

    @Test("@spec CLOUD-1.48: When a schedule has run since a run failed to start, the Mac shall not report that failure, even if the later run is no longer listed.")
    func aLaterRunClearsAFailedStart() throws {
        let failed = [CloudAgentFailedRun(deploymentID: "depl_1", createdAt: start, message: "No environment")]
        // The later run's session was archived, so only the schedule remembers it.
        let recovered = fold([], [.fixture(lastRun: start + hour)], failed: failed)
        #expect(recovered.first?.problem == nil)
        #expect(fold([], nil, failed: failed, previous: recovered).first?.problem == nil)
        #expect(fold([], [.fixture(lastRun: start - hour)], failed: failed).first?.problem == "A run couldn’t start")
        #expect(fold([], [.fixture()], failed: failed).first?.problem == "A run couldn’t start")
    }

    @Test("@spec CLOUD-1.10: The Mac shall show cloud agents active within 14 days, plus pinned or adopted ones, except those hidden or belonging to an unchecked agent.")
    func visibility() throws {
        let day = 24 * hour
        var record = try #require(fold([.fixture("sesn_a")]).first)
        #expect(record.isVisible(now: start + 13 * day, hiddenAgents: []))
        #expect(!record.isVisible(now: start + 15 * day, hiddenAgents: []))
        record.preferences.isAdopted = true
        #expect(record.isVisible(now: start + 15 * day, hiddenAgents: []))
        record.preferences = .init(isPinned: true)
        #expect(record.isVisible(now: start + 15 * day, hiddenAgents: []))
        #expect(!record.isVisible(now: start, hiddenAgents: ["agent_1"]))
        record.preferences.isHidden = true
        #expect(!record.isVisible(now: start, hiddenAgents: []))
    }

    @Test("@spec CLOUD-1.11: If a response omits a pinned cloud agent, then the Mac shall keep its last known row.")
    func omissionKeepsPins() {
        var previous = fold([.fixture("sesn_a"), .fixture("sesn_b"), .fixture("sesn_c")] + runs(1), [.fixture()])
        for index in previous.indices {
            if previous[index].id == "sesn_a" { previous[index].preferences.isPinned = true }
            if previous[index].id == "sesn_b" { previous[index].preferences.isAdopted = true }
        }
        #expect(Set(fold([], full: false, previous: previous).map(\.id)) == ["sesn_a", "sesn_b", "sesn_c", "depl_1"])
        #expect(Set(fold([], full: true, previous: previous).map(\.id)) == ["sesn_a", "sesn_b", "depl_1"])
    }

    @Test func unreadableDeploymentsKeepTheSchedule() throws {
        let previous = fold(runs(1), [.fixture(nextRun: start + 9 * hour)])
        let record = try #require(fold(runs(2), nil, previous: previous).first)
        #expect(record.displayName == "Nightly" && record.isPinned)
        #expect(record.nextRun == start + 9 * hour)
        #expect(record.runs.count == 2)
    }

    @Test func partialReadsMergeRuns() throws {
        let previous = fold(runs(2), [.fixture()])
        let newer = CloudAgentSession.fixture("sesn_1", title: "Updated", created: start + hour, updated: start + 5 * hour, deployment: "depl_1")
        let record = try #require(fold([newer], [.fixture()], full: false, previous: previous).first)
        #expect(record.runs.map(\.id) == ["sesn_1", "sesn_0"])
        #expect(record.lastActivity == start + 5 * hour)
    }

    @Test("@spec CLOUD-1.12: When a cloud session has no usable title, the Mac shall name it after its agent.")
    func names() {
        func name(_ title: String?, agent: String? = "Triage") -> String? {
            fold([.fixture("sesn_a", title: title, agentName: agent)]).first?.displayName
        }
        #expect(name(nil) == "Triage" && name("") == "Triage" && name(" \n ") == "Triage")
        #expect(name("a\nb") == "a b")
        #expect(name(String(repeating: "x", count: 300))?.count == 80)
        #expect(name(nil, agent: nil) == "Cloud agent")
    }
}
#endif
