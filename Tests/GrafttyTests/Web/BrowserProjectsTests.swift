import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
struct BrowserProjectsTests {
    private let here = WorktreeOrigin(deviceID: .init(value: "here"), deviceLabel: "Studio", relayDepth: 0)
    private let there = WorktreeOrigin(deviceID: .init(value: "there"), deviceLabel: "Laptop", relayDepth: 1)

    @Test("@spec WEB-14.1: When the web client asks for projects, the application shall list the Mac project column's projects in the same order, with one entry for a project on several hosts, its icon or initials, and a reason when its hosts are not connected.")
    func projects() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("macs-\(UUID().uuidString).json")
        var browser = BrowserRemoteWorktrees(
            model: RemoteMacsModel(store: RemoteMacStore(storeURL: file)), localDeviceID: here.deviceID, cloudInputs: { .init() })
        browser.savedProjects = { [here, there] in [
            SidebarProject(id: "there:solo", repositoryID: "relay-repository-2", name: "solo", owner: there, isAvailable: false, rank: "c"),
            SidebarProject(id: "there:app", repositoryID: "relay-repository-1", name: "app", owner: there,
                           originKey: "github.com/me/app", rank: "b"),
            SidebarProject(id: "here:app", repositoryID: "/r/app", name: "app", owner: here, iconRevision: "r1",
                           originKey: "github.com/me/app", rank: "b"),
        ] }
        let projects = browser.projects()
        #expect(projects.map(\.name) == ["app", "solo"])
        #expect(projects[0].memberIDs == ["there:app", "here:app"])
        #expect(projects[0].isOnSeveralHosts)
        #expect(projects[0].icon == WebProject.Icon(repositoryID: "/r/app", revision: "r1"))
        #expect(projects[0].status == nil)
        #expect(projects[1].initials == "SO")
        #expect(projects[1].icon == nil)
        #expect(projects[1].status == "Offline")
    }
}
