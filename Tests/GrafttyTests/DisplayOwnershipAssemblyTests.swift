import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("Display ownership assembly")
struct DisplayOwnershipAssemblyTests {
    @Test
    func terminalManagerExposesInjectedDisplayOwnershipStoreIdentity() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-display-ownership-a.sock")
        let store = SessionDisplayOwnershipStore()

        manager.displayOwnershipStore = store

        #expect(manager.displayOwnershipStore === store)
    }

    @Test("@spec OWN-1.15: When a device takes control in one pane, the application shall apply that choice to subsequent opens across the same worktree while keeping other worktrees independent.")
    func worktreeChoiceSpansPaneSessions() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-display-ownership-worktree.sock")
        let store = SessionDisplayOwnershipStore()
        manager.displayOwnershipStore = store
        func pane(_ path: String) -> String {
            let session = PaneSessionID()
            manager.recordPaneSession(session, for: PaneSlotID(), worktreePath: path)
            return ZmxLauncher.sessionName(for: session)
        }
        let first = pane("/one")
        let sibling = pane("/one")
        let other = pane("/two")
        _ = store.attachClient(sessionName: first, clientID: .init("phone"), kind: .ios,
                               role: .interactive, visible: true, grid: .daemonFallback, identity: "phone")
        _ = store.claimOwner(sessionName: first, clientID: .init("phone"), kind: .ios, grid: .daemonFallback)
        func openMac(_ name: String) -> Bool {
            _ = store.attachClient(sessionName: name, clientID: .init("mac"), kind: .mac,
                                   role: .interactive, visible: true, grid: .daemonFallback)
            return store.claimOwnerIfOwnerlessOrCurrent(sessionName: name, clientID: .init("mac"),
                                                        kind: .mac, grid: .daemonFallback).accepted
        }
        #expect(!openMac(sibling))
        #expect(openMac(other))
        let resumed = store.attachClient(sessionName: sibling, clientID: .init("new"), kind: .ios,
                                         role: .interactive, visible: true, grid: .daemonFallback, identity: "phone")
        #expect(resumed.ownerClientID == .init("new"))
        store.removeWorktree(atPath: "/one")
        #expect(openMac(pane("/one")))
    }

    @Test
    func isolatedTerminalManagersCanUseDifferentOwnershipStores() throws {
        let firstManager = TerminalManager(socketPath: "/tmp/graftty-display-ownership-b.sock")
        let secondManager = TerminalManager(socketPath: "/tmp/graftty-display-ownership-c.sock")
        let firstStore = SessionDisplayOwnershipStore()
        let secondStore = SessionDisplayOwnershipStore()
        firstManager.displayOwnershipStore = firstStore
        secondManager.displayOwnershipStore = secondStore

        // Each independent store accepts its first interactive attachment.
        _ = firstManager.displayOwnershipStore?.attachClient(
            sessionName: "shared-session-name",
            clientID: DisplayClientID("mac-client"),
            kind: .mac,
            role: .interactive,
            visible: true,
            grid: try DisplayGrid(cols: 80, rows: 24)
        )
        _ = firstManager.displayOwnershipStore?.claimOwner(
            sessionName: "shared-session-name",
            clientID: DisplayClientID("mac-client"),
            kind: .mac,
            grid: try DisplayGrid(cols: 80, rows: 24)
        )
        _ = secondManager.displayOwnershipStore?.attachClient(
            sessionName: "shared-session-name",
            clientID: DisplayClientID("web-client"),
            kind: .web,
            role: .interactive,
            visible: true,
            grid: try DisplayGrid(cols: 100, rows: 30)
        )
        _ = secondManager.displayOwnershipStore?.claimOwner(
            sessionName: "shared-session-name",
            clientID: DisplayClientID("web-client"),
            kind: .web,
            grid: try DisplayGrid(cols: 100, rows: 30)
        )

        #expect(firstManager.displayOwnershipStore?.snapshot(sessionName: "shared-session-name").ownerClientID == DisplayClientID("mac-client"))
        #expect(secondManager.displayOwnershipStore?.snapshot(sessionName: "shared-session-name").ownerClientID == DisplayClientID("web-client"))
        #expect(firstManager.displayOwnershipStore !== secondManager.displayOwnershipStore)
    }

    @Test
    func webServerControllerRetainsInjectedDisplayOwnershipStoreIdentity() {
        let previousEnabled = UserDefaults.standard.object(forKey: "WebAccessEnabled")
        defer {
            if let previousEnabled {
                UserDefaults.standard.set(previousEnabled, forKey: "WebAccessEnabled")
            } else {
                UserDefaults.standard.removeObject(forKey: "WebAccessEnabled")
            }
        }
        UserDefaults.standard.set(false, forKey: "WebAccessEnabled")
        let injected = SessionDisplayOwnershipStore()
        let replacement = SessionDisplayOwnershipStore()
        let controller = WebServerController(
            settings: WebAccessSettings(),
            zmxExecutable: URL(fileURLWithPath: "/dev/null"),
            zmxDir: URL(fileURLWithPath: "/tmp"),
            displayOwnershipStore: injected
        )

        #expect(controller.displayOwnershipStoreForTests === injected)

        controller.setDisplayOwnershipStore(replacement)

        #expect(controller.displayOwnershipStoreForTests === replacement)
    }
}
