#if os(macOS)
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

private let start = Date(timeIntervalSince1970: 1_760_000_000)

struct CloudAgentRowsTests {
    private func connection(_ name: String = "Team", workspace: String = "wrkspc_fixture") -> CloudConnection {
        var config = CloudConnection()
        config.name = name
        config.workspace = workspace
        return config
    }

    private func record(_ id: String, _ connection: CloudConnection, repositories: [String] = [], phase: CloudAgentPhase = .finished) -> CloudAgentRecord {
        CloudAgentRecord(id: id, connectionID: connection.id, kind: .session, title: "Demo",
                         runs: [.fixture(id)], phase: phase, nextRun: nil, problem: nil, isPaused: false, repositories: repositories,
                         agentID: "agent_1", lastActivity: start, preferences: .init(isPinned: true))
    }

    private func inputs(_ records: [CloudAgentRecord], _ connections: [CloudConnection], known: Set<String> = [],
                        failed: Set<UUID> = []) -> CloudAgentSidebarInputs {
        CloudAgentRows.inputs(records: records, connections: connections, failedConnections: failed, knownOrigins: known)
    }

    @Test("@spec CLOUD-1.20: When a cloud agent uses a repository open in Graftty, the Mac shall list it in that project.")
    func matchesRepositories() throws {
        let config = connection()
        let key = try #require(GitRepositoryOrigin.parse("git@github.com:example/app.git")?.identityKey)
        let result = inputs([record("sesn_a", config, repositories: ["https://github.com/example/other", "https://github.com/example/app"])],
                            [config], known: [key])
        let project = try #require(result.projects.first)
        #expect(project.originKey == key && project.name == "app")
        #expect(result.rows.first?.sidebar?.projectID == project.id)

        let device = RemoteDeviceID(value: "mac")
        let local = SidebarProject(id: "local", repositoryID: "/app", name: "app",
                                   owner: .init(deviceID: device, deviceLabel: "Mac", relayDepth: 0), originKey: key)
        let merged = SidebarMergedRows.make(projects: [local] + result.projects, localRows: [], remoteRows: result.rows,
                                            localDeviceID: device, availability: { _ in .reachable })
        #expect(merged.projects.count == 1)
    }

    @Test("@spec CLOUD-1.21: If a cloud agent has no repository open in Graftty, then the Mac shall list it in a group named after its connection.")
    func groupsByConnection() throws {
        let config = connection()
        let result = inputs([record("sesn_a", config, repositories: ["https://github.com/example/app"]), record("sesn_b", config)], [config])
        #expect(result.projects.map(\.name) == ["Team"])
        #expect(result.projects.first?.originKey == nil)
        #expect(Set(result.rows.compactMap { $0.sidebar?.projectID }) == Set(result.projects.map(\.id)))
        #expect(inputs([record("sesn_a", connection(""))], []).rows.isEmpty)
    }

    @Test("@spec CLOUD-1.22: When two connections reach the same cloud session, the Mac shall list it once.")
    func deduplicates() {
        let first = connection("One"), second = connection("Two"), other = connection("Three", workspace: "wrkspc_other")
        let result = inputs([record("sesn_a", first), record("sesn_a", second)], [first, second], failed: [first.id])
        #expect(result.rows.count == 1)
        // The connection that still works supplies the row.
        #expect(result.projects.map(\.name) == ["Two"] && result.unavailableProjects.isEmpty)
        let ids = [first, second, other].map { MergedWorktreeList.identity(inputs([record("sesn_a", $0)], [$0]).rows[0]) }
        #expect(ids[0] == ids[1] && ids[0] != ids[2])
    }

    @Test("@spec CLOUD-1.23: While a cloud connection is unavailable, the Mac shall keep its rows visible and mark them not connected.")
    func unavailable() {
        let config = connection()
        let result = inputs([record("sesn_a", config)], [config], failed: [config.id])
        #expect(result.rows.count == 1)
        #expect(result.unavailableProjects == Set(result.projects.map(\.id)))
        #expect(result.projects.first?.statusLabel == "Not connected")
    }

    @Test func aFailedConnectionIsMarkedEvenInASharedProject() throws {
        // API keys don't say which workspace they reach, so two of them share a host.
        var works = connection("One"), failed = connection("Two")
        works.auth = .direct
        failed.auth = .direct
        let url = "https://github.com/example/app"
        let key = try #require(GitRepositoryOrigin.parse(url)?.identityKey)
        let result = inputs([record("sesn_a", works, repositories: [url]), record("sesn_b", failed, repositories: [url], phase: .working)],
                            [works, failed], known: [key], failed: [failed.id])
        let unavailable = result.rows.filter { result.unavailableProjects.contains(SidebarProjection.projectID($0)) }
        #expect(unavailable.compactMap { $0.sidebar?.id.split(separator: ":").last } == ["sesn_b"])
        let merged = SidebarMergedRows.make(projects: result.projects, localRows: [], remoteRows: result.rows,
                                            localDeviceID: nil, availability: { _ in .reachable })
        #expect(merged.projects.count == 1 && merged.projects.first?.isOnSeveralHosts == false)
    }

    @Test func rowFieldsCarryNoLocalFolderOrPrivateNames() throws {
        let config = connection()
        let row = try #require(inputs([record("sesn_a", config, phase: .needsApproval)], [config]).rows.first)
        #expect(row.path.hasPrefix("graftty-cloud://cloud-"))
        #expect(!String(describing: row).contains("wrkspc_fixture"))
        #expect(row.displayName == "Demo" && row.displayBranch.isEmpty)
        #expect(row.origin?.deviceLabel == "Team" && row.origin?.relayDepth == 0)
        #expect(row.sidebar?.isPinned == true && row.sidebar?.activityTime == start.timeIntervalSinceReferenceDate)
        #expect(row.cloud == .init(provider: "claude", phase: .needsApproval, nextRun: nil, isPaused: false, problem: nil))
    }
}
#endif
