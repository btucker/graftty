#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyMobileKit

@Suite("ClientDeviceIDStore")
struct ClientDeviceIDStoreTests {

    private func makeTempDir() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("loadOrGenerateAndPersist round-trips the same ID across store instances")
    func roundTripsAcrossInstances() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = try ClientDeviceIDStore(directory: dir).loadOrGenerateAndPersist()
        let second = try ClientDeviceIDStore(directory: dir).loadOrGenerateAndPersist()

        #expect(first == second)
        #expect(!first.value.isEmpty)
    }

    @Test("A corrupt file is backed up and a fresh ID is generated")
    func recoversFromCorruptFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("client-device-id.json")
        try Data("not json".utf8).write(to: fileURL)

        let id = try ClientDeviceIDStore(directory: dir).loadOrGenerateAndPersist()
        #expect(!id.value.isEmpty)

        let backups = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("client-device-id.json.corrupt-") }
        #expect(backups.count == 1)
    }

    private struct LegacyStoredID: Decodable {
        struct DeviceID: Decodable { let value: String }
        let version: Int
        let deviceID: DeviceID
    }

    @Test("A client-device-id.json written by earlier releases loads unchanged")
    func loadsFixtureWrittenByEarlierReleases() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = #"{"version":1,"deviceID":{"value":"6F9619FF-8B86-D011-B42D-00C04FC964FF"}}"#
        try Data(fixture.utf8).write(to: dir.appendingPathComponent("client-device-id.json"))

        let loaded = try ClientDeviceIDStore(directory: dir).loadOrGenerateAndPersist()
        #expect(loaded == RemoteDeviceID(value: "6F9619FF-8B86-D011-B42D-00C04FC964FF"))
    }

    @Test("A client-device-id.json written by the current store decodes with the earlier reader")
    func currentWriterOutputDecodesWithEarlierReader() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try ClientDeviceIDStore(directory: dir).loadOrGenerateAndPersist()

        let data = try Data(contentsOf: dir.appendingPathComponent("client-device-id.json"))
        let legacy = try JSONDecoder().decode(LegacyStoredID.self, from: data)
        #expect(legacy.version == 1)
        #expect(legacy.deviceID.value == id.value)
        let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
        #expect(Set(keys) == ["version", "deviceID"])
    }
}
#endif
