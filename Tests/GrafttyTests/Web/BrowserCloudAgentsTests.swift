import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

private struct OneSession: CloudAgentSource {
    let capabilities: Set<CloudAgentCapability> = []

    func snapshot(full: Bool, refreshing ids: Set<String>) async throws -> CloudAgentSnapshot {
        let now = Date()
        return CloudAgentSnapshot(sessions: [.init(id: "sesn_1", title: "Demo", status: .idle, createdAt: now, updatedAt: now,
            agentID: "agent_1", agentName: "Triage", repositories: [], deploymentID: nil)], deployments: [], failedRuns: [])
    }

    func phase(of session: CloudAgentSession) async throws -> CloudAgentPhase { .needsApproval }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BrowserCloudAgentsTests {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-\(UUID().uuidString).json")

    private func browser(opened: @escaping @MainActor (String) -> Void = { _ in }) async -> BrowserRemoteWorktrees {
        var connection = CloudConnection()
        connection.name = "Team"
        connection.workspace = "wrkspc_fixture"
        let store = CloudAgentStore(file: file, source: { _ in OneSession() }, now: Date.init)
        store.update(connections: [connection])
        await store.settle()
        let remotes = RemoteMacStore(storeURL: file.appendingPathExtension("macs"))
        return BrowserRemoteWorktrees(
            model: RemoteMacsModel(store: remotes), localDeviceID: .init(value: "here"), cloudAgents: store,
            cloudInputs: { store.sidebarInputs(knownOrigins: []) },
            cloudChat: { opened($0); return .unavailable("fixture") })
    }

    @Test("@spec WEB-12.11: When a browser renames, pins or hides a cloud agent, the application shall make the same change as the Mac sidebar's menu, and shall refuse a command for a cloud agent it does not list.")
    func commands() async throws {
        let browser = await browser()
        let row = try #require(browser.rows().first)
        #expect(row.cloud?.phase == .needsApproval)
        #expect(await browser.manage(.rename(worktreeID: row.path, name: "Night triage")) == .ok)
        #expect(await browser.manage(.setWorktreePinned(repositoryID: "", worktreeID: row.path, isPinned: true)) == .ok)
        #expect(browser.rows().first?.displayName == "Night triage")
        #expect(browser.rows().first?.sidebar?.isPinned == true)
        #expect(await browser.manage(.delete(worktreeID: row.path, force: false)) == .ok)
        #expect(browser.rows().isEmpty)
        guard case .error(code: "not-found", _, _, _) = await browser.manage(.rename(worktreeID: row.path, name: "x")) else {
            Issue.record("expected not-found"); return
        }
    }

    @Test func chatOpensOnlyAListedAgent() async throws {
        var opened: [String] = []
        let browser = await browser { opened.append($0) }
        let row = try #require(browser.rows().first)
        #expect(browser.chat(worktreePath: row.path, agentID: "cloud", features: .fullChat) != nil)
        #expect(opened == [MergedWorktreeList.identity(row)])
        #expect(browser.chat(worktreePath: "graftty-cloud://other/sesn_1", agentID: "cloud", features: .fullChat) != nil)
        #expect(opened.count == 1)
    }

    @Test func aFailedConnectionKeepsItsRowsMarked() async throws {
        var browser = await browser()
        #expect(browser.rows().first?.cloud?.isUnavailable == nil)
        var inputs = browser.cloudInputs()
        inputs.unavailableProjects = Set(inputs.projects.map(\.id))
        browser.cloudInputs = { [inputs] in inputs }
        #expect(browser.rows().first?.cloud?.isUnavailable == true)
    }
}
