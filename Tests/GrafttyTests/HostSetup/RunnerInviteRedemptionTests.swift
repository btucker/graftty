import CryptoKit
import Foundation
import Testing
import GrafttyProtocol
import GrafttyRemoteClient
@testable import GrafttyKit
@testable import Graftty

@MainActor
struct RunnerInviteRedemptionTests {
    private final class Saved: @unchecked Sendable { var endpoints: [TailcatEndpoint] = [] }

    @MainActor private struct Fixture {
        let root = URL.temporaryDirectory.appendingPathComponent("runner-invite-\(UUID())")
        let saved = Saved()
        var pins: PinnedHostStore { PinnedHostStore(directory: root.appendingPathComponent("pins")) }
        func model() async -> RemoteMacsModel {
            let model = RemoteMacsModel(store: RemoteMacStore(storeURL: root.appendingPathComponent("remotes.json")), maintenancePins: pins)
            await model.loadSavedRemotes()
            return model
        }
        func redemption(enroll: TailcatInviteClient.Enroll? = nil) -> RunnerInviteRedemption {
            let saved = saved
            return RunnerInviteRedemption(client: TailcatInviteClient(pinnedHostStore: pins, enroll: enroll,
                saveTailcatEndpoint: { endpoint, _ in saved.endpoints.append(endpoint) }))
        }
    }

    private static func identity(name: String = "Build Box", keyByte: UInt8 = 4) -> LinuxHostIdentity {
        LinuxHostIdentity(deviceID: "runner-id", displayName: name,
                          publicKey: Data(repeating: keyByte, count: 32).base64EncodedString(), port: 8801)
    }

    @Test("@spec REMOTE-33.44: When a client displays a paired host, the application shall identify Linux runners and Macs by their paired device kind, including after reload and through a relay, and use a generic host icon when the kind is unknown.", arguments: [RemoteDeviceKind.linux, .mac])
    func presentsPairedHostKind(_ kind: RemoteDeviceKind) async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = await fixture.model()
        let host = try fixture.redemption().save(identity: Self.identity(), endpoint: .init(address: "fixture", port: 8801),
                                                  hostKind: kind, model: model)
        #expect(model.pairedKind(for: host) == kind)
        let reloaded = await fixture.model()
        let summaries = await reloaded.remoteMacConnectionSummaries()
        let summary = try #require(summaries.first)
        #expect(summary.kind == kind)
        #expect(summary.kind?.displayLabel == (kind == .linux ? "Linux runner" : "Mac"))
        #expect(RemoteDeviceKind.hostSymbol(summary.kind) == (kind == .linux ? "server.rack" : "desktopcomputer"))
        let bytes = try JSONEncoder().encode(summary)
        #expect(try JSONDecoder().decode(RemoteMacConnectionSummary.self, from: bytes).kind == kind)
        var legacy = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        legacy.removeValue(forKey: "kind")
        let old = try JSONDecoder().decode(RemoteMacConnectionSummary.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.kind == nil)
        #expect(RemoteDeviceKind.hostSymbol(old.kind) == "network")
    }

    @Test("@spec REMOTE-33.18: When the user adds a runner with an invite, the application shall pin the invite key and save the runner with the Tailcat transport and no OpenSSH destination.")
    func savesInvitedRunner() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = await fixture.model()
        let endpoint = TailcatEndpoint(address: "fixture", port: 8801)
        let remote = try fixture.redemption().save(identity: Self.identity(), endpoint: endpoint, model: model)
        #expect(remote.transport == .tailcat)
        #expect(remote.maintenanceDestination == nil)
        #expect(remote.directEndpoint == nil)
        #expect(fixture.saved.endpoints == [endpoint])
        #expect(try fixture.pins.get(id: remote.id)?.kind == .linux)
        #expect(try fixture.pins.get(id: remote.id)?.publicKey.rawRepresentation == Data(repeating: 4, count: 32))
    }

    @Test("@spec REMOTE-33.19: When an invite names a runner already saved with the same key, the application shall replace the saved entry; if the key differs, then the application shall refuse it.")
    func replacesSameKeyAndRefusesChangedKey() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = await fixture.model()
        let endpoint = TailcatEndpoint(address: "fixture", port: 8801)
        _ = try fixture.redemption().save(identity: Self.identity(), endpoint: endpoint, model: model)
        _ = try fixture.redemption().save(identity: Self.identity(name: "Renamed"), endpoint: endpoint, model: model)
        #expect(model.savedRemoteMacs.count == 1)
        #expect(model.savedRemoteMacs.first?.label == "Renamed")
        #expect(throws: TailcatInviteClientError.identityConflict) {
            try fixture.redemption().save(identity: Self.identity(keyByte: 5), endpoint: endpoint, model: model)
        }
        #expect(model.savedRemoteMacs.count == 1)
    }

    @Test("@spec REMOTE-33.31: When the user adds a Mac with an invite, the application shall pin and save it as a Mac rather than as a Linux runner.")
    func savesInvitedMacAsMac() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = await fixture.model()
        let endpoint = TailcatEndpoint(address: "fixture", port: 8801)
        let remote = try fixture.redemption().save(identity: Self.identity(name: "Studio Mac"), endpoint: endpoint,
                                                   hostKind: .mac, model: model)
        #expect(try fixture.pins.get(id: remote.id)?.kind == .mac)
        #expect(remote.transport == .tailcat)
    }

    @Test("@spec REMOTE-33.41: When the user pastes a Mac's invite into Add Remote Host, the application shall enroll this Mac with the host over Tailcat, then save the host as a Mac reached over Tailcat.")
    func pastedMacInviteEnrollsThenSaves() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = await fixture.model()
        let endpoint = TailcatEndpoint(address: "fixture", port: 8801)
        let invite = HostInvite(identity: Self.identity(name: "Studio Mac"), endpoint: endpoint,
                                secret: Data(repeating: 9, count: RunnerInviteBook.secretLength),
                                expiresAt: Date().addingTimeInterval(600), hostKind: .mac)
        let enrolled = Saved()
        let redemption = fixture.redemption { _, _, _, endpoint, _ in enrolled.endpoints.append(endpoint) }
        let remote = try await redemption.redeem(
            inviteText: invite.encoded(), clientKey: .init(),
            clientDeviceID: RemoteDeviceID(value: "this-mac"), clientDisplayName: "This Mac", model: model)
        #expect(enrolled.endpoints == [endpoint])
        #expect(try fixture.pins.get(id: remote.id)?.kind == .mac)
        #expect(remote.transport == .tailcat)
        #expect(fixture.saved.endpoints == [endpoint])
    }
}
