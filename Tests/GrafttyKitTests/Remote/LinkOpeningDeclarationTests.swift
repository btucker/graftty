import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("""
@spec REMOTE-9.32: While a remote client leads a pane, the host shall keep its declaration that it opens links through visibility changes, control claims and a returning leader, and shall treat the leader as undeclared once it disconnects, attaches again without the declaration, attaches as a preview or loses control to a client without it.
""")
struct LinkOpeningDeclarationTests {
    private let session = "main"
    private let store = SessionDisplayOwnershipStore()
    private let broadcaster = DisplayOwnershipBroadcaster()

    private func coordinator(_ id: String) -> TerminalAttachCoordinator {
        TerminalAttachCoordinator(
            sessionName: session, clientID: DisplayClientID(id), defaultKind: .mac, ownerIdentity: "ssh-device:\(id)",
            ownershipStore: store, broadcaster: broadcaster, sendText: { _ in }, resize: { _ in }, write: { _ in }
        )
    }

    private func hello(_ opensLinks: Bool?, role: DisplayClientRole = .interactive, visible: Bool = true) -> WebControlEnvelope {
        .hello(clientID: .init("viewer"), kind: .mac, role: role, visible: visible, cols: 80, rows: 24, opensLinks: opensLinks)
    }

    private var takeControl: WebControlEnvelope {
        .takeControl(clientID: .init("viewer"), kind: .mac, cols: 80, rows: 24)
    }

    private var owner: DisplayOwnershipSnapshot { store.snapshot(sessionName: session) }

    @Test func survivesVisibilityAndClaims() {
        let mac = coordinator("mac")
        mac.handleControl(hello(true, visible: false))
        #expect(owner.isOwnerless)
        #expect(!owner.ownerOpensLinks)
        for step in [WebControlEnvelope.visibility(.visible), .visibility(.hidden), .visibility(.visible), takeControl,
                     .ownerResize(clientID: .init("viewer"), epoch: 1, cols: 90, rows: 30)] {
            mac.handleControl(step)
            #expect(owner.ownerClientID == .init("mac"))
            #expect(owner.ownerOpensLinks, "\(step)")
        }
    }

    @Test func followsTheLeader() {
        let mac = coordinator("mac"), older = coordinator("older")
        mac.handleControl(hello(true))
        older.handleControl(hello(nil))
        #expect(owner.ownerClientID == .init("older"))
        #expect(!owner.ownerOpensLinks)
        mac.handleControl(takeControl)
        #expect(owner.ownerOpensLinks)
        // This claim attaches the client without any hello.
        let silent = coordinator("silent")
        silent.handleControl(takeControl)
        #expect(owner.ownerClientID == .init("silent"))
        #expect(!owner.ownerOpensLinks)
    }

    @Test func returnsWithTheLeaderAfterAFailedClaim() throws {
        let mac = coordinator("mac")
        mac.handleControl(hello(true))
        let before = owner
        _ = store.attachClient(sessionName: session, clientID: .init("local"), kind: .mac, role: .interactive,
                               visible: true, grid: .daemonFallback)
        let claim = store.claimOwner(sessionName: session, clientID: .init("local"), kind: .mac, grid: .daemonFallback)
        #expect(claim.accepted)
        #expect(!owner.ownerOpensLinks)
        _ = store.restoreOwnerAfterFailedClaim(
            sessionName: session, failedClientID: .init("local"), failedKind: .mac, failedEpoch: claim.snapshot.epoch,
            previousOwnerClientID: before.ownerClientID, previousOwnerKind: before.ownerKind, previousGrid: before.grid
        )
        #expect(owner.ownerClientID == .init("mac"))
        #expect(owner.ownerOpensLinks)
    }

    @Test func endsWithoutTheDeclaration() {
        let mac = coordinator("mac")
        mac.handleControl(hello(true))
        #expect(owner.ownerOpensLinks)
        mac.handleControl(hello(nil))
        #expect(!owner.ownerOpensLinks)
        mac.handleControl(hello(true))
        mac.handleControl(hello(true, role: .preview))
        #expect(owner.ownerClientID == .init("mac"))
        #expect(!owner.ownerOpensLinks)
        mac.handleControl(hello(true))
        #expect(owner.ownerOpensLinks)
        // Leadership is retained for a returning device, but nothing would fetch an offer now.
        mac.detach()
        #expect(owner.ownerClientID == .init("mac"))
        #expect(!owner.ownerOpensLinks)
    }

    @Test func reachesOwnershipBroadcasts() throws {
        final class Sent: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func append(_ value: String) { lock.withLock { values.append(value) } }
            var latest: DisplayOwnershipSnapshot? {
                lock.withLock { values }.reversed().lazy.compactMap {
                    guard case .ownership(let snapshot)? = try? WebControlEnvelope.parse(Data($0.utf8)) else { return nil }
                    return snapshot
                }.first
            }
        }
        let sent = Sent()
        let mac = TerminalAttachCoordinator(
            sessionName: session, clientID: .init("mac"), defaultKind: .mac, ownershipStore: store,
            broadcaster: broadcaster, sendText: { sent.append($0) }, resize: { _ in }, write: { _ in }
        )
        mac.handleControl(hello(true))
        #expect(sent.latest?.ownerClientID == .init("viewer"))
        #expect(sent.latest?.ownerOpensLinks == true)
    }
}
