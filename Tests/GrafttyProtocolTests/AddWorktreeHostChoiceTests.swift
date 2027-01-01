import Foundation
import Testing
@testable import GrafttyProtocol

@Suite("@spec REMOTE-13.45: When the user adds a worktree, the application shall offer existing checkouts and paired hosts that need project setup, preferring a reachable existing checkout by default.")
struct AddWorktreeHostChoiceTests {
    private func choice(_ id: String, _ availability: HostAvailability = .reachable, host: String? = nil, path: String? = nil) -> AddWorktreeHostChoice {
        AddWorktreeHostChoice(id: id, host: host ?? id, path: path, availability: availability)
    }
    @Test func suggestsOnlyUnambiguousCloneURLs() {
        #expect(RemoteProjectSetup.suggestedOrigin("github.com/example/app") == "https://github.com/example/app")
        #expect(RemoteProjectSetup.suggestedOrigin("https://forge.example/app.git") == "https://forge.example/app.git")
        #expect(RemoteProjectSetup.suggestedOrigin("ssh://git@forge.example/app.git").isEmpty)
        #expect(RemoteProjectSetup.suggestedOrigin(nil).isEmpty)
    }
    @Test func defaultsToLastUsed() {
        let result = AddWorktreeHostChoice.defaultChoice([choice("a"), choice("b")], lastUsedID: "b")
        #expect(result?.choice.id == "b")
        #expect(result?.wakesOnOpen == false)
    }
    @Test func offersMissingHostsOnceAndKeepsExistingCheckouts() {
        let checkedOut = RemoteDeviceID(value: "existing")
        let empty = RemoteDeviceID(value: "empty")
        let hosts = [checkedOut, empty, empty].map { AddWorktreeHostChoice(setupHost: $0, host: "Box", availability: .reachable) }
        let missing = AddWorktreeHostChoice.missing(hosts, choice: \.self, existing: [checkedOut])
        #expect(missing.map(\.id) == [AddWorktreeHostChoice.setupID(empty)])
        #expect(missing.first?.label.contains("Set Up Project") == true)
        #expect(AddWorktreeHostChoice.showsRow(missing))
        #expect(AddWorktreeHostChoice.defaultChoice([choice("existing")] + missing, lastUsedID: missing.first?.id)?.choice.id == "existing")
    }
    @Test("@spec GIT-5.48: When first-time host setup finishes, Add Worktree shall keep an explicit launch choice or select an installed agent, opening a shell when none was selected.")
    func launchChoiceAfterSetup() throws {
        var agent = WorktreeAgentConfiguration()
        agent.selectInstalledAgent([.claude])
        #expect(agent.launchAgent && agent.provider == "claude")
        agent.selectInstalledAgent([.codex])
        #expect(agent.provider == "claude")
        var shell = WorktreeAgentConfiguration()
        shell.selectInstalledAgent([])
        #expect(!shell.launchAgent)
        #expect(try JSONDecoder().decode(WorktreeAgentConfiguration.self, from: JSONEncoder().encode(shell)) == shell)
    }
    @Test("The agent chosen during host setup replaces what the form preselected for the previous host.", arguments: [[], [.codex]] as [Set<TeamHookRuntime>])
    func setupChoiceReplacesThePreselection(previousHost: Set<TeamHookRuntime>) {
        var agent = WorktreeAgentConfiguration()
        agent.applyHostDefault(nil, installed: previousHost)
        agent.selectInstalledAgent([.claude])
        #expect(agent.launchAgent && agent.provider == "claude")
        // The form opens again for the new host, whose own default is another agent.
        agent.applyHostDefault(.codex, installed: [.codex, .claude])
        #expect(agent.launchAgent && agent.provider == "claude")
    }
    @Test func remembersPreparedCheckoutAfterItsFirstSnapshot() {
        let device = RemoteDeviceID(value: "box")
        let preparedID = AddWorktreeHostChoice.checkoutID(device, "/projects/app")
        let snapshot = AddWorktreeHostChoice(id: "member", host: "Box", path: "/projects/app",
                                            availability: .reachable, owner: device)
        #expect(AddWorktreeHostChoice.defaultChoice([choice("local"), snapshot], lastUsedID: preparedID)?.choice == snapshot)
    }
    @Test func unknownLastUsedFallsBackToFirst() {
        #expect(AddWorktreeHostChoice.defaultChoice([choice("a"), choice("b")], lastUsedID: "gone")?.choice.id == "a")
    }
    @Test func sleepingLastUsedDefersToAwakeHost() {
        let result = AddWorktreeHostChoice.defaultChoice([choice("a"), choice("b", .wakeable)], lastUsedID: "b")
        #expect(result?.choice.id == "a")
        #expect(result?.wakesOnOpen == false)
    }
    @Test func allAsleepWakesLastUsed() {
        let result = AddWorktreeHostChoice.defaultChoice([choice("a", .wakeable), choice("b", .wakeable)], lastUsedID: "b")
        #expect(result?.choice.id == "b")
        #expect(result?.wakesOnOpen == true)
    }
    @Test func offlineDisabled() {
        #expect(!choice("a", .offline).isSelectable)
        #expect(choice("a", .wakeable).isSelectable)
        #expect(AddWorktreeHostChoice.defaultChoice([choice("a", .offline), choice("b", .wakeable)], lastUsedID: "a")?.choice.id == "b")
        #expect(AddWorktreeHostChoice.defaultChoice([choice("a", .offline)], lastUsedID: nil) == nil)
    }
    @Test func hiddenForOneHost() {
        #expect(!AddWorktreeHostChoice.showsRow([choice("a")]))
        #expect(AddWorktreeHostChoice.showsRow([choice("a"), choice("b")]))
    }
    @Test func twoCheckoutsOnOneHostShowPath() {
        let labels = AddWorktreeHostChoice.labeled([choice("a", host: "box", path: "/srv/one"), choice("b", host: "box", path: "/srv/two"), choice("c", host: "mini", path: "/srv/one")])
        #expect(labels.map(\.label) == ["box · /srv/one", "box · /srv/two", "mini"])
    }
    @Test("@spec REMOTE-13.102: While the user has not chosen a configuration source, mobile Add Worktree shall copy configuration only to a runner, and only from the project's sole other reachable checkout.")
    func onlyRunnersReceiveConfigurationByDefault() {
        var mac = RemoteRepositoryInfo(id: "/repo", displayName: "app", origin: nil, defaultBranchStatus: nil, branches: [])
        mac.supportsRunnerEnvironment = true
        var runner = mac
        runner.supportsRunnerClaudeProfile = true
        #expect(AddWorktreeHostChoice.defaultConfigurationSource([choice("a")], for: mac) == nil)
        #expect(AddWorktreeHostChoice.defaultConfigurationSource([choice("a")], for: runner)?.id == "a")
        #expect(AddWorktreeHostChoice.defaultConfigurationSource([choice("a", .wakeable)], for: runner) == nil)
        #expect(AddWorktreeHostChoice.defaultConfigurationSource([choice("a"), choice("b")], for: runner) == nil)
    }
}
