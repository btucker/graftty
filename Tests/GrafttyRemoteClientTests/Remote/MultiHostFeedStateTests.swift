import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyRemoteClient

@Suite("@spec IPAD-1.33: While the app shows worktrees from several paired hosts, the application shall merge their rows and projects, show cached rows for disconnected hosts with wake details, and keep each row tied to the host that delivered it.")
struct MultiHostFeedStateTests {
    private let hostA = UUID(), hostB = UUID()
    private let deviceA = RemoteDeviceID(value: "a"), deviceB = RemoteDeviceID(value: "b")

    private func row(_ name: String, device: RemoteDeviceID, depth: Int = 0, path: String? = nil) -> WorktreePanes {
        WorktreePanes(path: path ?? "/\(device.value)/\(name)", displayName: name, repoDisplayName: "app", displayBranch: name, state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: WorktreeOrigin(deviceID: device, deviceLabel: device.value, relayDepth: depth),
            sidebar: .init(id: "\(device.value):repo:\(name)", projectID: "\(device.value):repo"))
    }
    private func project(_ device: RemoteDeviceID, depth: Int = 0) -> SidebarProject {
        SidebarProject(id: "\(device.value):repo", repositoryID: "/r", name: "app",
                       owner: WorktreeOrigin(deviceID: device, deviceLabel: device.value, relayDepth: depth), originKey: "k/app")
    }
    private func state(wakeableB: Bool = false) -> MultiHostFeedState {
        var state = MultiHostFeedState()
        state.setHosts([.init(id: hostA, label: "a", deviceID: deviceA, isWakeable: false),
                        .init(id: hostB, label: "b", deviceID: deviceB, isWakeable: wakeableB)])
        return state
    }

    @Test func mergesRowsAndKnowsWhichHostDelivered() {
        var state = state()
        state.apply(rows: [row("one", device: deviceA)], projects: [project(deviceA)], from: hostA)
        state.apply(rows: [row("two", device: deviceB)], projects: [project(deviceB)], from: hostB)
        #expect(Set(state.rows.map(\.displayName)) == ["one", "two"])
        #expect(state.hostID(for: row("two", device: deviceB)) == hostB)
        #expect(state.merged(localDeviceID: nil).projects.count == 1)
    }
    @Test func renamingPairedHostRelabelsItsRowsAndPreservesRelayOwnership() {
        var state = state()
        let direct = row("direct", device: deviceA)
        let relayed = row("relayed", device: deviceB, depth: 1)
        state.apply(rows: [direct, relayed], projects: [project(deviceA), project(deviceB, depth: 1)], from: hostA)
        state.setHosts([.init(id: hostA, label: "Build Mac", deviceID: deviceA, isWakeable: false, customLabel: "Build Mac")])

        #expect(state.rows.map(\.origin?.deviceLabel) == ["Build Mac", "b"])
        #expect(state.projects.map(\.owner?.deviceLabel) == ["Build Mac", "b"])
        #expect(state.hostID(for: direct) == hostA)
        #expect(state.hostID(for: relayed) == hostA)
        #expect(state.presentedRows(of: hostA).map(\.origin?.deviceLabel) == ["Build Mac", "b"])
        #expect(state.rawRows(of: hostA) == [direct, relayed])
    }

    @Test func samePathOnTwoHostsDistinct() {
        var state = state()
        state.apply(rows: [row("w", device: deviceA, path: "/same")], projects: [], from: hostA)
        state.apply(rows: [row("w", device: deviceB, path: "/same")], projects: [], from: hostB)
        #expect(state.rows.count == 2)
        #expect(state.hostID(for: row("w", device: deviceB, path: "/same")) == hostB)
    }
    @Test func relayedRowPrefersDirectHost() {
        var state = state()
        state.apply(rows: [row("two", device: deviceB, depth: 1, path: "relay-1")], projects: [project(deviceB, depth: 1)], from: hostA)
        #expect(state.hostID(for: row("two", device: deviceB, depth: 1, path: "relay-1")) == hostA)
        state.apply(rows: [row("two", device: deviceB)], projects: [project(deviceB)], from: hostB)
        #expect(state.rows.map(\.path) == ["/b/two"])
        #expect(state.hostID(for: state.rows[0]) == hostB)
    }
    @Test func showsCachedRowsBeforeConnecting() {
        var state = state(wakeableB: true)
        state.setCache(.init(projects: [project(deviceB)], rows: [row("sat", device: deviceB)]), for: hostB)
        #expect(state.rows.map(\.displayName) == ["sat"])
        let merged = state.merged(localDeviceID: nil)
        #expect(merged.projects[0].availability == .wakeable)
        #expect(merged.sections(for: merged.projects[0].id).temporary[0].availability == .wakeable)
    }

    @Test("@spec REMOTE-2.37: While a paired host has saved wake details but no live report, the application shall label its cached projects and worktrees as not connected without inferring that the host is asleep, and retain their reconnect actions.")
    func wakeMetadataDoesNotAssertHostSleep() throws {
        var state = state(wakeableB: true)
        state.setCache(.init(projects: [project(deviceB)], rows: [row("cached", device: deviceB)]), for: hostB)
        for _ in 0..<2 {
            let merged = state.merged(localDeviceID: nil)
            let project = try #require(merged.projects.first)
            let row = try #require(merged.sections(for: project.id).temporary.first)
            #expect(project.representative.statusLabel == "Not connected")
            #expect(state.availability(of: hostB).connectionLabel == "Not connected")
            #expect(SidebarMergedRows.hostText(row, isLocal: false)?.contains("not connected") == true)
            #expect(project.representative.isAvailable)
            #expect(state.hostID(for: row.row) == hostB)
            // A failed connection must not turn wake capability into sleep evidence.
            state.markUnavailable(hostB)
        }
    }
    @Test func cacheIsIgnoredWithoutWakeAddresses() {
        var state = state(wakeableB: false)
        state.setCache(.init(projects: [project(deviceB)], rows: [row("sat", device: deviceB)]), for: hostB)
        #expect(state.rows.isEmpty)
    }
    @Test func liveFrameReplacesCache() {
        var state = state(wakeableB: true)
        state.setCache(.init(projects: [project(deviceB)], rows: [row("old", device: deviceB)]), for: hostB)
        state.apply(rows: [row("new", device: deviceB)], projects: [project(deviceB)], from: hostB)
        #expect(state.rows.map(\.displayName) == ["new"])
        #expect(state.merged(localDeviceID: nil).projects[0].availability == .reachable)
    }
    @Test func goingUnavailableFallsBackToLastFrameAsAsleep() {
        var state = state(wakeableB: true)
        state.apply(rows: [row("new", device: deviceB)], projects: [project(deviceB)], from: hostB)
        state.markUnavailable(hostB)
        #expect(state.rows.map(\.displayName) == ["new"])
        #expect(state.merged(localDeviceID: nil).projects[0].availability == .wakeable)
    }
    @Test func otherUnavailableHostHidesRowsAndIsOffline() {
        var state = state(wakeableB: false)
        state.apply(rows: [row("new", device: deviceB)], projects: [project(deviceB)], from: hostB)
        state.markUnavailable(hostB)
        #expect(state.rows.isEmpty)
        let merged = state.merged(localDeviceID: nil)
        #expect(merged.projects[0].availability == .offline)
        #expect(merged.offlineHosts(for: merged.projects[0].id) == ["b"])
    }
    @Test func removedHostLeaves() {
        var state = state()
        state.apply(rows: [row("two", device: deviceB)], projects: [project(deviceB)], from: hostB)
        state.setHosts([.init(id: hostA, label: "a", deviceID: deviceA, isWakeable: false)])
        #expect(state.rows.isEmpty)
    }
    @Test func rawRowsStayPerHost() {
        var state = state()
        state.apply(rows: [row("one", device: deviceA)], projects: [], from: hostA)
        #expect(state.rawRows(of: hostA).map(\.displayName) == ["one"])
        #expect(state.rawRows(of: hostB).isEmpty)
    }
    @Test func everySleepingHostLoadsItsCache() {
        var state = MultiHostFeedState()
        state.setHosts([.init(id: hostA, label: "a", deviceID: deviceA, isWakeable: true),
                        .init(id: hostB, label: "b", deviceID: deviceB, isWakeable: true)])
        state.loadCaches { device in .init(projects: [project(device)], rows: [row(device.value, device: device)]) }
        #expect(Set(state.rows.map(\.displayName)) == ["a", "b"])
    }
    @Test func cacheLoadSkipsHostsThatAlreadyHaveRows() {
        var state = state(wakeableB: true)
        state.apply(rows: [row("live", device: deviceB)], projects: [project(deviceB)], from: hostB)
        state.markUnavailable(hostB)
        state.loadCaches { device in .init(projects: [], rows: [row("stale", device: device)]) }
        #expect(state.rows.map(\.displayName) == ["live"])
    }
    @Test func wakeDetailsLearnedWhileConnectedMakeTheHostSleepNotVanish() {
        var state = state(wakeableB: false)
        state.apply(rows: [row("two", device: deviceB)], projects: [project(deviceB)], from: hostB)
        state.setWakeable(true, for: hostB)
        state.markUnavailable(hostB)
        #expect(state.needsReconnect(hostB))
        #expect(state.rows.map(\.displayName) == ["two"])
    }
    @Test func sleepingRowsAreNotLive() {
        var state = state(wakeableB: true)
        state.apply(rows: [row("one", device: deviceA)], projects: [project(deviceA)], from: hostA)
        state.setCache(.init(projects: [project(deviceB)], rows: [row("sat", device: deviceB)]), for: hostB)
        #expect(state.rows.count == 2)
        #expect(state.liveRows.map(\.displayName) == ["one"])
    }
    @Test func liveRelayBeatsCachedDirectRoute() {
        var state = state(wakeableB: true)
        state.setCache(.init(projects: [project(deviceB)], rows: [row("two", device: deviceB, path: "/b/two")]), for: hostB)
        state.apply(rows: [row("two", device: deviceB, depth: 1, path: "relay-1")], projects: [project(deviceB, depth: 1)], from: hostA)
        #expect(state.rows.map(\.path) == ["relay-1"])
        #expect(state.hostID(for: state.rows[0]) == hostA)
        #expect(state.projects.map(\.owner?.relayDepth) == [1])
        #expect(state.availability(of: state.projects[0]) == .reachable)
    }
    @Test func mergedListsAClientsPlaceholderRows() {
        var state = state()
        state.apply(rows: [row("one", device: deviceA)], projects: [project(deviceA)], from: hostA)
        let merged = state.merged(localDeviceID: nil, rows: state.rows + [row("creating", device: deviceA)])
        #expect(Set(merged.sections(for: merged.projects[0].id).temporary.map(\.row.displayName)) == ["one", "creating"])
    }
    @Test func olderHostWithoutMetadataStillListed() {
        var state = state()
        let legacy = WorktreePanes(path: "/w", displayName: "w", repoDisplayName: "app", displayBranch: "w", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        state.apply(rows: [legacy], projects: [], from: hostA)
        #expect(state.rows.count == 1)
        #expect(state.hostID(for: legacy) == hostA)
        #expect(state.merged(localDeviceID: nil).projects.count == 1)
    }

    @Test("@spec PERF-1.71: While a host is already live in MultiHostFeedState, when a single-host delta updates rows with unchanged identities and relay depths, the application shall update deliveries in-place without a full multi-host rebuild and short-circuit identical frames.")
    func singleHostDeltaUpdatesInPlaceAndShortCircuitsIdenticalFrames() {
        var state = state()
        let initialA = [row("one", device: deviceA), row("two", device: deviceA)]
        let initialB = [row("three", device: deviceB)]
        let projectsA = [project(deviceA)]
        let projectsB = [project(deviceB)]
        state.apply(rows: initialA, projects: projectsA, from: hostA)
        state.apply(rows: initialB, projects: projectsB, from: hostB)
        let rebuildsAfterInit = state.fullRebuildCount

        // Identical frame short-circuits without mutating or rebuilding.
        let unchangedResult = state.applyIfChanged(rows: initialA, projects: projectsA, from: hostA)
        #expect(!unchangedResult)
        #expect(state.fullRebuildCount == rebuildsAfterInit)

        // Updating a single row's displayName/attention while preserving identity and relayDepth updates in-place.
        let updatedFirst = WorktreePanes(
            path: initialA[0].path, displayName: "one-updated", repoDisplayName: "app", displayBranch: "one",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: "Ready for review",
            layout: nil, origin: initialA[0].origin, sidebar: initialA[0].sidebar
        )
        let updatedA = [updatedFirst, initialA[1]]
        let inPlaceResult = state.applyIfChanged(rows: updatedA, projects: projectsA, from: hostA)
        #expect(inPlaceResult)
        #expect(state.fullRebuildCount == rebuildsAfterInit)

        // Must match a freshly built MultiHostFeedState bit-for-bit.
        var reference = self.state()
        reference.apply(rows: updatedA, projects: projectsA, from: hostA)
        reference.apply(rows: initialB, projects: projectsB, from: hostB)
        #expect(state == reference)
        #expect(state.rows.first(where: { $0.path == updatedFirst.path })?.attentionText == "Ready for review")

        // Changing row count falls back to full rebuild and still matches reference.
        let expandedA = updatedA + [row("four", device: deviceA)]
        let expandedResult = state.applyIfChanged(rows: expandedA, projects: projectsA, from: hostA)
        #expect(expandedResult)
        #expect(state.fullRebuildCount == rebuildsAfterInit + 1)
        reference.apply(rows: expandedA, projects: projectsA, from: hostA)
        #expect(state == reference)
    }
}
