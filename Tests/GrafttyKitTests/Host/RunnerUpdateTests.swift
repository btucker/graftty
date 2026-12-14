import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

struct RunnerUpdateTests {
    @Test("@spec REMOTE-33.59: When a paired Mac sets automatic updates on a supported container runner, the runner shall persist the opt-in independently of manual update requests and report its current setting and version.")
    func persistsSetting() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = RunnerUpdateSettings(directory: root, version: "1.0.0")
        #expect(settings.status.automatic == false)
        try settings.apply(.automatic(true))
        try settings.apply(.checkNow)
        let reopened = RunnerUpdateSettings(directory: root, version: "1.0.1")
        #expect(reopened.status.automatic)
        #expect(reopened.status.version == "1.0.1")
        #expect(reopened.status.phase == .checking)
        try reopened.apply(.automatic(false))
        #expect(!settings.status.automatic)
        #expect(settings.status.phase == .checking)
        #expect(RunnerUpdateSettings.container(state: root, environment: [:]) == nil)
    }

    @Test @MainActor
    func requiresTrustedMac() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"),
                                       zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let runtime = try HeadlessHostRuntime(configuration: config, initialState: AppState(repos: []))
        let settings = RunnerUpdateSettings(directory: root.appendingPathComponent("updates"), version: "1.0.0")
        runtime.runnerUpdates = settings
        let request = WorktreeManagementRequest.runnerUpdate(.automatic(true))
        let store = TrustedPeerStore(directory: config.identityDirectory)
        _ = await runtime.manage(request)
        #expect(!settings.status.automatic)
        for (index, kind) in [RemoteDeviceKind.linux, .mac].enumerated() {
            let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: UInt8(index), count: 32))
            let peer = TrustedPeer(id: .init(value: "device-\(index)"), kind: kind, publicKey: key, displayName: "test",
                                   capabilities: .defaultsAfterPairing, pairedAt: Date(), lastSeenAt: nil)
            try store.add(peer)
            await PairedHostRequest.$identity.withValue(.init(deviceID: peer.id, fingerprint: peer.fingerprint)) {
                _ = await runtime.manage(request)
            }
            #expect(settings.status.automatic == (kind == .mac))
        }
    }

    @Test("@spec REMOTE-33.60: When the Mac receives a runner update capability, the Devices pane shall offer automatic updates and an immediate update check for that runner only.")
    func wireCompatibility() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        for action in [RunnerUpdateAction.automatic(false), .automatic(true), .checkNow] {
            let request = WorktreeManagementRequest.runnerUpdate(action)
            #expect(try decoder.decode(WorktreeManagementRequest.self, from: encoder.encode(request)) == request)
        }
        let old = RemoteHostPresentation(ghosttyConfig: "", keybindings: .init(bindings: [:]))
        #expect(try decoder.decode(RemoteHostPresentation.self, from: encoder.encode(old)).runnerUpdate == nil)
        let status = RunnerUpdateStatus(version: "1.0.0", automatic: true, phase: .waiting)
        let reply = WorktreeManagementResponse.hostPresentation(.init(ghosttyConfig: "", keybindings: .init(bindings: [:]), runnerUpdate: status))
        #expect(try decoder.decode(WorktreeManagementResponse.self, from: encoder.encode(reply)) == reply)
    }
}
