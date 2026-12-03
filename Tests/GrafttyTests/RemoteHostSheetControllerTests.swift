import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import Testing

@testable import Graftty
@testable import GrafttyKit

@Suite("Remote host sheets") @MainActor
struct RemoteHostSheetControllerTests {
    private let client = LinuxHostTrustRequest(deviceID: "dev", displayName: "Mac", publicKey: "key")

    private func makeModel() -> RemoteMacsModel {
        let url = URL.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        return RemoteMacsModel(store: RemoteMacStore(storeURL: url))
    }

    @Test func setupFailurePresentsNothing() {
        let c = RemoteHostSheetController(model: makeModel(), makeSetupClient: { throw CocoaError(.fileReadUnknown) })
        c.presentLinuxHostSetup()
        #expect(c.linuxSetup == nil)
        #expect(c.setupError != nil)
    }

    @Test func setupSuccessPresentsWithClient() {
        let c = RemoteHostSheetController(model: makeModel(), makeSetupClient: { client })
        c.presentLinuxHostSetup()
        #expect(c.linuxSetup?.client == client)
        #expect(c.isShowingAddRemoteMac)
        #expect(c.setupError == nil)
    }

    @Test func maintenanceNeedsAMaintainableHost() throws {
        let c = RemoteHostSheetController(model: makeModel(), makeSetupClient: { client })
        let offline = RemoteMac(
            id: RemoteDeviceID(value: "runner"), label: "Runner",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x22, count: 32)),
            lastKnownBaseURL: nil, addedAt: Date(timeIntervalSince1970: 1_700_000_000))
        c.presentMaintenance(for: offline)
        #expect(c.pendingMaintenance == nil)
    }

    @Test func addRemoteMacPresentsSheet() {
        let c = RemoteHostSheetController(model: makeModel(), makeSetupClient: { client })
        c.presentAddRemoteMac()
        #expect(c.isShowingAddRemoteMac)
    }
}
