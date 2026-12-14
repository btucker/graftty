import CryptoKit
import Foundation
import GrafttyProtocol
import Testing
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@testable import GrafttyRemoteClient

@Suite("PinnedHostStore Tests")
struct PinnedHostStoreTests {
    @Test("@spec PERSIST-5.18: If a pinned-host list cannot be read for a non-decoding reason, then the application shall reject reads and mutations with the read error and preserve all saved pins for a later retry.")
    func transientReadFailurePreservesPins() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let saved = makeHost()
        let added = makeHost()
        try store.add(saved)
        let url = dir.appendingPathComponent("pinned-hosts.json")
        let bytes = try Data(contentsOf: url)
        let denied = PinnedHostStore(directory: dir, readData: { _ in
            throw CocoaError(.fileReadNoPermission)
        })
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.list() }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.add(added) }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.upsertAfterPairing(added) }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.remove(id: saved.id) }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.update(saved) }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.refreshConnectionMetadata(saved) }
        #expect(try Data(contentsOf: url) == bytes)
        try store.add(added)
        #expect(Set(try store.list().map(\.id)) == [saved.id, added.id])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["pinned-hosts.json"])
    }

    @Test("@spec PERSIST-5.14: If corrupt pinned-host data cannot be moved aside during a connection metadata refresh, then the client shall surface the recovery error and preserve the original file.", .enabled(if: geteuid() != 0, "Root bypasses directory write permissions"))
    func connectionRefreshPreservesCorruptionWhenBackupFails() throws {
        let dir = try makeTempDir()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = PinnedHostStore(directory: dir)
        let host = makeHost()
        let url = dir.appendingPathComponent("pinned-hosts.json")
        let original = Data("{broken".utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)

        #expect(throws: CocoaError.self) { try store.refreshConnectionMetadata(host) }
        #expect(try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int == 0o500)
        var reportedError: (any Error)?
        try TailcatHostDialer.persistRefreshedPin(host, using: store.refreshConnectionMetadata) {
            reportedError = $0
        }
        #expect(reportedError is CocoaError)
        #expect(try Data(contentsOf: url) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["pinned-hosts.json"])

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        #expect(throws: PinnedHostStore.Error.notFound) { try store.refreshConnectionMetadata(host) }
        let backups = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        #expect(backups.count == 1)
        let backup = try #require(backups.first)
        #expect(backup.lastPathComponent.hasPrefix("pinned-hosts.json.corrupt."))
        #expect(try Data(contentsOf: backup) == original)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("@spec REMOTE-2.14: When a paired host supplies verified wake addresses, the client shall retain them across launches, while existing saved hosts without wake metadata shall continue to decode.")
    func wakeMetadataRoundTripAndLegacyDecoding() throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = Curve25519.Signing.PrivateKey()
        var host = makeHost()
        host.wakeOnLAN = try WakeOnLANAdvertisement(
            hostDeviceID: host.id,
            targets: [WakeOnLANTarget(macAddress: "02:11:22:33:44:55", ipv4Address: "192.168.1.10")],
            signingKey: key
        )
        try PinnedHostStore(directory: directory).add(host)
        #expect(try PinnedHostStore(directory: directory).get(id: host.id)?.wakeOnLAN == host.wakeOnLAN)
        let encoded = try JSONEncoder.iso8601().encode(host)
        var legacyJSON = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyJSON.removeValue(forKey: "wakeOnLAN")
        let legacy = try JSONDecoder.iso8601().decode(PinnedHost.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        #expect(legacy.wakeOnLAN == nil)
        #expect(legacy.id == host.id)
    }

    @Test("@spec REMOTE-2.24: When a dial refreshes connection metadata after a concurrent pairing edit, the client shall preserve the current pairing fields and update only routes, last successful route, wake addresses, and connection time.")
    func connectionRefreshPreservesPairingEdits() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let original = makeHost()
        try store.add(original)
        let repaired = PinnedHost(
            id: original.id, kind: .linux, publicKey: original.publicKey,
            displayName: "Repaired", pinnedAt: original.pinnedAt.addingTimeInterval(1),
            pairingURL: URL(string: "http://new.local:8800/v2/pairing")!
        )
        try store.upsertAfterPairing(repaired)
        var refreshed = original
        refreshed.routes = [RemoteConnectionRoute(kind: .lan, baseURL: URL(string: "http://new.local:8800")!)]
        refreshed.lastSuccessfulRoute = refreshed.routes.first
        refreshed.lastConnectedAt = Date(timeIntervalSince1970: 1_800_000_000)
        refreshed.wakeOnLAN = try WakeOnLANAdvertisement(
            hostDeviceID: original.id,
            targets: [WakeOnLANTarget(macAddress: "02:11:22:33:44:55", ipv4Address: "192.168.1.10")],
            signingKey: Curve25519.Signing.PrivateKey()
        )

        try TailcatHostDialer.persistRefreshedPin(refreshed, using: store.refreshConnectionMetadata) { _ in Issue.record("unexpected write failure") }

        var expected = repaired
        expected.routes = refreshed.routes
        expected.lastSuccessfulRoute = refreshed.lastSuccessfulRoute
        expected.lastConnectedAt = refreshed.lastConnectedAt
        expected.wakeOnLAN = refreshed.wakeOnLAN
        #expect(try store.get(id: original.id) == expected)
    }

    @Test("@spec REMOTE-2.25: If a pin is removed or its key changes during a dial, then the client shall reject the connection metadata refresh and leave the current pairing unchanged.")
    func connectionRefreshRejectsRevokedOrRotatedPin() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let original = makeHost()
        let repaired = PinnedHost(
            id: original.id, kind: .linux, publicKey: makeHost().publicKey,
            displayName: "Rotated", pinnedAt: original.pinnedAt,
            pairingURL: original.pairingURL
        )
        try store.add(original)
        try store.upsertAfterPairing(repaired)
        #expect(throws: PinnedHostStore.Error.identityChanged) {
            try TailcatHostDialer.persistRefreshedPin(original, using: store.refreshConnectionMetadata) { _ in Issue.record("trust change must fail the dial") }
        }
        #expect(try store.get(id: original.id) == repaired)
        try store.remove(id: original.id)
        #expect(throws: PinnedHostStore.Error.notFound) {
            try TailcatHostDialer.persistRefreshedPin(original, using: store.refreshConnectionMetadata) { _ in Issue.record("revocation must fail the dial") }
        }
        #expect(try store.get(id: original.id) == nil)
    }

    @Test("@spec REMOTE-2.28: While multiple pinned-host store instances access the same file, the client shall serialize their read-modify-write operations so each completed update is retained.")
    func connectionRefreshSerializesSeparateStoreHandles() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hosts = (0..<32).map { makeHost(name: "Host \($0)") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for host in hosts {
                group.addTask { try PinnedHostStore(directory: dir).add(host) }
            }
            try await group.waitForAll()
        }
        #expect(Set(try PinnedHostStore(directory: dir).list().map(\.id)) == Set(hosts.map(\.id)))
    }

    func makeTempDir() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func makeHost(
        name: String = "Test Host",
        kind: RemoteDeviceKind = .mac,
        byte: UInt8 = 0x01,
        pinnedAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        lastConnectedAt: Date? = nil
    ) -> PinnedHost {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = try! RemoteIdentityPublicKey(rawRepresentation: privateKey.publicKey.rawRepresentation)
        return PinnedHost(
            id: .generate(),
            kind: kind,
            publicKey: publicKey,
            displayName: name,
            pinnedAt: pinnedAt,
            lastConnectedAt: lastConnectedAt,
            pairingURL: URL(string: "https://host.local:8800/v2/pairing")!
        )
    }

    // MARK: - Add and retrieve

    @Test("Add and retrieve a host by ID")
    func addAndRetrieve() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)
        let host = makeHost(name: "My Mac")
        try store.add(host)

        let retrieved = try store.get(id: host.id)
        #expect(retrieved != nil)
        #expect(retrieved!.id == host.id)
        #expect(retrieved!.displayName == "My Mac")
    }

    // MARK: - Retrieve by fingerprint

    @Test("get(fingerprint:) retrieves the correct host")
    func getByFingerprint() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)
        let host = makeHost(name: "Fingerprint Host")
        try store.add(host)

        let retrieved = try store.get(fingerprint: host.fingerprint)
        #expect(retrieved != nil)
        #expect(retrieved!.id == host.id)
    }

    // MARK: - Update

    @Test("update() changes displayName and pairingURL")
    func updateHost() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)
        var host = makeHost(name: "Old Name")
        try store.add(host)

        host.displayName = "New Name"
        host.pairingURL = URL(string: "https://newhost.local:9900/v2/pairing")!
        try store.update(host)

        let retrieved = try store.get(id: host.id)
        #expect(retrieved?.displayName == "New Name")
        #expect(retrieved?.pairingURL.absoluteString == "https://newhost.local:9900/v2/pairing")
    }

    // MARK: - Remove

    @Test("remove() makes the host absent from list and get returns nil")
    func removeHost() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)
        let host = makeHost()
        try store.add(host)

        try store.remove(id: host.id)

        let retrieved = try store.get(id: host.id)
        #expect(retrieved == nil)

        let list = try store.list()
        #expect(!list.contains(where: { $0.id == host.id }))
    }

    // MARK: - Duplicate fingerprint rejection

    @Test("add throws duplicateFingerprint when host with same fingerprint is added")
    func rejectsDuplicateFingerprint() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)

        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = try RemoteIdentityPublicKey(rawRepresentation: privateKey.publicKey.rawRepresentation)

        let host1 = PinnedHost(
            id: .generate(),
            kind: .mac,
            publicKey: publicKey,
            displayName: "Host 1",
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_000),
            pairingURL: URL(string: "https://host1.local:8800/v2/pairing")!
        )
        let host2 = PinnedHost(
            id: .generate(),
            kind: .mac,
            publicKey: publicKey,
            displayName: "Host 2",
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_000),
            pairingURL: URL(string: "https://host2.local:8800/v2/pairing")!
        )

        try store.add(host1)
        #expect(throws: PinnedHostStore.Error.duplicateFingerprint) {
            try store.add(host2)
        }
    }

    @Test("pairing upsert replaces a rotated key for the same device ID")
    func pairingUpsertReplacesRotatedKey() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let original = makeHost(name: "Before Rotation")
        let replacementKey = try RemoteIdentityPublicKey(
            rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        )
        let replacement = PinnedHost(
            id: original.id,
            kind: original.kind,
            publicKey: replacementKey,
            displayName: "After Rotation",
            pinnedAt: original.pinnedAt.addingTimeInterval(1),
            pairingURL: original.pairingURL
        )

        try store.add(original)
        try store.upsertAfterPairing(replacement)

        #expect(try store.list() == [replacement])
        #expect(try store.get(id: original.id)?.publicKey == replacementKey)
    }

    @Test("pairing upsert still rejects a fingerprint owned by another device ID")
    func pairingUpsertRejectsFingerprintOwnedByAnotherDevice() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let existing = makeHost()
        let collision = PinnedHost(
            id: .generate(),
            kind: .mac,
            publicKey: existing.publicKey,
            displayName: "Imposter",
            pinnedAt: existing.pinnedAt,
            pairingURL: existing.pairingURL
        )
        try store.add(existing)

        #expect(throws: PinnedHostStore.Error.duplicateFingerprint) {
            try store.upsertAfterPairing(collision)
        }
    }

    // MARK: - List sort order

    @Test("list() returns hosts sorted by lastConnectedAt desc, pinnedAt desc as tiebreak")
    func listSorting() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // Host A: connected 1 hour ago
        let hostA = makeHost(name: "A", pinnedAt: base.addingTimeInterval(-7200), lastConnectedAt: base.addingTimeInterval(-3600))
        // Host B: never connected, pinned 2 hours ago
        let hostB = makeHost(name: "B", pinnedAt: base.addingTimeInterval(-7200))
        // Host C: connected most recently (30 min ago)
        let hostC = makeHost(name: "C", pinnedAt: base.addingTimeInterval(-3600), lastConnectedAt: base.addingTimeInterval(-1800))
        // Host D: never connected, pinned 1 hour ago (more recent than B)
        let hostD = makeHost(name: "D", pinnedAt: base.addingTimeInterval(-3600))

        try store.add(hostA)
        try store.add(hostB)
        try store.add(hostC)
        try store.add(hostD)

        let list = try store.list()
        let names = list.map(\.displayName)

        // Expected order: C (connected -30min), A (connected -60min), D (never, pinned -60min), B (never, pinned -120min)
        #expect(names == ["C", "A", "D", "B"], "Expected C, A, D, B — got: \(names)")
    }

    // MARK: - Persistence across instances

    @Test("Stable persistence: a new store on the same directory sees prior adds")
    func stablePersistence() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store1 = PinnedHostStore(directory: dir)
        let host = makeHost(name: "Persistent Host")
        try store1.add(host)

        let store2 = PinnedHostStore(directory: dir)
        let list = try store2.list()
        #expect(list.count == 1)
        #expect(list[0].displayName == "Persistent Host")
        #expect(list[0].id == host.id)
    }

    @Test("Protocol v1 pinned hosts are discarded and must be paired again")
    func protocolV1HostsAreDiscarded() throws {
        struct LegacyEnvelope: Encodable {
            let version: Int
            let hosts: [PinnedHost]
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacyHost = makeHost(name: "Needs Re-pairing")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(LegacyEnvelope(version: 1, hosts: [legacyHost]))
            .write(to: dir.appendingPathComponent("pinned-hosts.json"))

        let store = PinnedHostStore(directory: dir)

        #expect(try store.list().isEmpty)
        #expect(try store.get(id: legacyHost.id) == nil)

        let replacement = makeHost(name: "Paired with v2")
        try store.add(replacement)
        #expect(try store.list().map(\.id) == [replacement.id])
    }

    // MARK: - update throws notFound

    @Test("update throws notFound for unknown host")
    func updateNotFound() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)
        let host = makeHost()
        #expect(throws: PinnedHostStore.Error.notFound) {
            try store.update(host)
        }
    }

    // MARK: - remove throws notFound

    @Test("remove throws notFound for unknown host")
    func removeNotFound() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)
        #expect(throws: PinnedHostStore.Error.notFound) {
            try store.remove(id: .generate())
        }
    }

    // MARK: - Missing file is not corruption

    @Test("Missing pinned-hosts.json returns empty list without creating a .corrupt backup")
    func missingFileReturnsEmptyWithoutCorruptBackup() throws {
        // Use a directory that exists but has no hosts file in it.
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PinnedHostStore(directory: dir)

        // list() on a never-written store must return [], not throw
        let list = try store.list()
        #expect(list.isEmpty, "Expected empty list when file has never been written")

        // Crucially: no .corrupt backup should be created
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backupFiles = contents.filter { $0.hasPrefix("pinned-hosts.json.corrupt.") }
        #expect(backupFiles.isEmpty, "A missing file must NOT create a .corrupt backup; found: \(contents)")
    }

    // MARK: - Corruption recovery

    @Test("Corrupt pinned-hosts.json is backed up; list returns empty; recovery add succeeds")
    func corruptFileIsBackedUpAndListReturnsEmpty() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("pinned-hosts.json")
        try "not json".data(using: .utf8)!.write(to: fileURL)

        let store = PinnedHostStore(directory: dir)

        let list = try store.list()
        #expect(list.isEmpty, "Expected empty list after corrupt file")

        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backupFiles = contents.filter { $0.hasPrefix("pinned-hosts.json.corrupt.") }
        #expect(!backupFiles.isEmpty, "Expected a backup file; found: \(contents)")

        let host = makeHost(name: "After Recovery")
        try store.add(host)
        let afterRecovery = try store.list()
        #expect(afterRecovery.count == 1, "Expected one host after recovery add")
        #expect(afterRecovery[0].displayName == "After Recovery")
    }

    @Test("@spec PERF-1.69: When PinnedHostStore reads an unchanged store file, the application shall serve lookups from a stat(2)-validated in-memory cache without re-reading disk and shall immediately reload when the file changes externally.")
    func statValidatedCacheHitsAndInvalidatesOnExternalWrite() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var count: Int { lock.withLock { value } }
            func increment() { lock.withLock { value += 1 } }
        }

        let writerReads = Counter()
        let writer = PinnedHostStore(directory: dir, readData: { url in
            writerReads.increment()
            return try Data(contentsOf: url)
        })
        let hostA = makeHost(name: "Host A")
        try writer.add(hostA)
        let readsAfterAdd = writerReads.count
        #expect(try writer.get(id: hostA.id)?.id == hostA.id)
        #expect(try writer.get(fingerprint: hostA.fingerprint)?.id == hostA.id)
        #expect(try writer.list().map(\.id) == [hostA.id])
        #expect(writerReads.count == readsAfterAdd)

        let readerReads = Counter()
        let reader = PinnedHostStore(directory: dir, readData: { url in
            readerReads.increment()
            return try Data(contentsOf: url)
        })
        #expect(try reader.get(id: hostA.id)?.id == hostA.id)
        #expect(readerReads.count == 1)
        #expect(try reader.get(fingerprint: hostA.fingerprint)?.id == hostA.id)
        #expect(try reader.list().count == 1)
        #expect(readerReads.count == 1)

        // External write via a separate handle invalidates reader's stat stamp immediately.
        let external = PinnedHostStore(directory: dir)
        let hostB = makeHost(name: "Host B")
        try external.add(hostB)
        #expect(try reader.get(id: hostB.id)?.id == hostB.id)
        #expect(readerReads.count == 2)
        #expect(try reader.list().count == 2)
        #expect(readerReads.count == 2)

        try external.remove(id: hostA.id)
        #expect(try reader.get(id: hostA.id) == nil)
        #expect(readerReads.count == 3)
    }
}
