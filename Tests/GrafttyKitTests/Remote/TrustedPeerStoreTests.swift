#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GrafttyProtocol
import Testing

@testable import GrafttyKit
import GrafttyTestSupport

@Suite("TrustedPeerStore Tests")
struct TrustedPeerStoreTests {
    @Test("@spec PERSIST-5.17: If a trusted-peer list cannot be read for a non-decoding reason, then the application shall reject reads and mutations with the read error and preserve all saved peers for a later retry.")
    func transientReadFailurePreservesPeers() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrustedPeerStore(directory: dir)
        let saved = makePeer()
        let added = makePeer()
        try store.add(saved)
        let url = dir.appendingPathComponent("trusted-peers.json")
        let bytes = try Data(contentsOf: url)
        let denied = TrustedPeerStore(directory: dir, readData: { _ in
            throw CocoaError(.fileReadNoPermission)
        })
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.list() }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.add(added) }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.upsertAfterPairing(added) }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.remove(id: saved.id) }
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.update(saved) }
        #expect(try Data(contentsOf: url) == bytes)
        try store.add(added)
        #expect(Set(try store.list().map(\.id)) == [saved.id, added.id])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).allSatisfy { !$0.contains(".corrupt") })
    }
    @Test("Opening an existing peer store restricts its legacy directory")
    func legacyDirectoryPermissions() throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TrustedPeerStore(directory: directory)
        let peer = makePeer()
        try store.add(peer)
        let fileURL = directory.appendingPathComponent("trusted-peers.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        #expect(try store.list().map(\.id) == [peer.id])
        #expect(try FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test
    func omittedWorktreeManagementFollowsTerminalControl() {
        let disabled = PairedDeviceCapabilities(
            terminalControl: .disabled,
            portTunnel: .disabled,
            screenView: .disabled,
            screenControl: .disabled
        )
        let allowed = PairedDeviceCapabilities(
            terminalControl: .allowed,
            portTunnel: .disabled,
            screenView: .disabled,
            screenControl: .disabled
        )

        #expect(disabled.worktreeManagement == .disabled)
        #expect(allowed.worktreeManagement == .allowed)
    }

    func makePeer(
        name: String = "Test Device",
        kind: RemoteDeviceKind = .iphone,
        lastSeenAt: Date? = nil,
        pairedAt: Date = Date()
    ) -> TrustedPeer {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = try! RemoteIdentityPublicKey(rawRepresentation: privateKey.publicKey.rawRepresentation)
        return TrustedPeer(
            id: .generate(),
            kind: kind,
            publicKey: publicKey,
            displayName: name,
            capabilities: .defaultsAfterPairing,
            pairedAt: pairedAt,
            lastSeenAt: lastSeenAt
        )
    }

    @Test("""
    @spec REMOTE-13.6: When an existing paired-device capability record \
    predates worktree-management permission, the application shall inherit \
    management permission from terminal control so upgrades neither silently \
    revoke trusted Macs nor grant management to disabled peers.
    """)
    func legacyCapabilitiesDeriveWorktreeManagementPermission() throws {
        func decode(terminalControl: String) throws
            -> PairedDeviceCapabilities {
            let json = """
            {
              "terminalControl": "\(terminalControl)",
              "portTunnel": "ask_each_time",
              "screenView": "disabled",
              "screenControl": "disabled"
            }
            """
            return try JSONDecoder().decode(
                PairedDeviceCapabilities.self,
                from: Data(json.utf8)
            )
        }

        #expect(
            try decode(terminalControl: "allowed").worktreeManagement
                == .allowed
        )
        #expect(
            try decode(terminalControl: "disabled").worktreeManagement
                == .disabled
        )
    }

    // MARK: - Add and retrieve

    @Test("Add and retrieve a peer by ID")
    func addAndRetrieve() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)
        let peer = makePeer(name: "My iPhone")

        try store.add(peer)

        let retrieved = try store.get(id: peer.id)
        #expect(retrieved != nil)
        #expect(retrieved!.id == peer.id)
        #expect(retrieved!.displayName == "My iPhone")
    }

    // MARK: - Update

    @Test("Update capabilities and displayName via update()")
    func updateCapabilitiesAndDisplayName() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)
        var peer = makePeer(name: "Old Name")
        try store.add(peer)

        peer.displayName = "New Name"
        peer.capabilities = PairedDeviceCapabilities(
            terminalControl: .allowed,
            portTunnel: .allowedLoopback,
            screenView: .allowed,
            screenControl: .disabled
        )
        try store.update(peer)

        let retrieved = try store.get(id: peer.id)
        #expect(retrieved?.displayName == "New Name")
        #expect(retrieved?.capabilities.portTunnel == .allowedLoopback)
        #expect(retrieved?.capabilities.screenView == .allowed)
    }

    // MARK: - Revoke

    @Test("Revoke (remove) a peer makes it absent from list and get returns nil")
    func revokePeer() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)
        let peer = makePeer()
        try store.add(peer)

        try store.remove(id: peer.id)

        let retrieved = try store.get(id: peer.id)
        #expect(retrieved == nil)

        let list = try store.list()
        #expect(!list.contains(where: { $0.id == peer.id }))
    }

    // MARK: - Duplicate fingerprint rejection

    @Test("add throws duplicateFingerprint when peer with same fingerprint is added")
    func rejectsDuplicateFingerprint() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)

        // Create two peers that share the same public key (same fingerprint)
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = try RemoteIdentityPublicKey(rawRepresentation: privateKey.publicKey.rawRepresentation)

        let peer1 = TrustedPeer(
            id: .generate(),
            kind: .iphone,
            publicKey: publicKey,
            displayName: "Device 1",
            capabilities: .defaultsAfterPairing,
            pairedAt: Date(),
            lastSeenAt: nil
        )
        let peer2 = TrustedPeer(
            id: .generate(),
            kind: .ipad,
            publicKey: publicKey,
            displayName: "Device 2",
            capabilities: .defaultsAfterPairing,
            pairedAt: Date(),
            lastSeenAt: nil
        )

        try store.add(peer1)

        #expect(throws: TrustedPeerStore.Error.duplicateFingerprint) {
            try store.add(peer2)
        }
    }

    @Test("pairing upsert replaces a rotated key for the same device ID")
    func pairingUpsertReplacesRotatedKey() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrustedPeerStore(directory: dir)
        let original = makePeer(name: "Before Rotation")
        let replacementKey = try RemoteIdentityPublicKey(
            rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        )
        let replacement = TrustedPeer(
            id: original.id,
            kind: original.kind,
            publicKey: replacementKey,
            displayName: "After Rotation",
            capabilities: .defaultsAfterPairing,
            pairedAt: original.pairedAt.addingTimeInterval(1),
            lastSeenAt: nil
        )

        try store.add(original)
        try store.upsertAfterPairing(replacement)

        let loaded = try store.get(id: original.id)
        let stored = try #require(loaded)
        #expect(try store.list().count == 1)
        #expect(stored.publicKey == replacementKey)
        #expect(stored.displayName == replacement.displayName)
    }

    @Test("pairing upsert still rejects a fingerprint owned by another device ID")
    func pairingUpsertRejectsFingerprintOwnedByAnotherDevice() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrustedPeerStore(directory: dir)
        let existing = makePeer()
        let collision = TrustedPeer(
            id: .generate(),
            kind: .ipad,
            publicKey: existing.publicKey,
            displayName: "Imposter",
            capabilities: .defaultsAfterPairing,
            pairedAt: existing.pairedAt,
            lastSeenAt: nil
        )
        try store.add(existing)

        #expect(throws: TrustedPeerStore.Error.duplicateFingerprint) {
            try store.upsertAfterPairing(collision)
        }
    }

    // MARK: - List sorting

    @Test("list() returns peers sorted by lastSeenAt desc, with pairedAt desc as tiebreak")
    func listSorting() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)
        let now = Date()

        // peer A: seen 1 hour ago
        let peerA = makePeer(name: "A", lastSeenAt: now.addingTimeInterval(-3600), pairedAt: now.addingTimeInterval(-7200))
        // peer B: never seen (nil lastSeenAt), paired 2 hours ago
        let peerB = makePeer(name: "B", lastSeenAt: nil, pairedAt: now.addingTimeInterval(-7200))
        // peer C: seen most recently (30 minutes ago)
        let peerC = makePeer(name: "C", lastSeenAt: now.addingTimeInterval(-1800), pairedAt: now.addingTimeInterval(-3600))
        // peer D: never seen (nil lastSeenAt), paired 1 hour ago (more recent than B)
        let peerD = makePeer(name: "D", lastSeenAt: nil, pairedAt: now.addingTimeInterval(-3600))

        try store.add(peerA)
        try store.add(peerB)
        try store.add(peerC)
        try store.add(peerD)

        let list = try store.list()
        let names = list.map(\.displayName)

        // Expected order: C (seen -30min), A (seen -60min), D (never seen, paired -60min), B (never seen, paired -120min)
        #expect(names == ["C", "A", "D", "B"],
                "Expected sort: C, A, D, B — got: \(names)")
    }

    // MARK: - contains(fingerprint:)

    @Test("contains(fingerprint:) returns true for present peer, false otherwise")
    func containsFingerprint() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)
        let peer = makePeer()
        let fp = peer.fingerprint

        #expect(try store.contains(fingerprint: fp) == false)

        try store.add(peer)

        #expect(try store.contains(fingerprint: fp) == true)

        // A different key's fingerprint should not be found
        let otherPeer = makePeer()
        #expect(try store.contains(fingerprint: otherPeer.fingerprint) == false)
    }

    // MARK: - Stable persistence

    @Test("Stable persistence: a new store on the same URL sees prior adds")
    func stablePersistence() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store1 = TrustedPeerStore(directory: dir)
        let peer = makePeer(name: "Persistent Device")
        try store1.add(peer)

        let store2 = TrustedPeerStore(directory: dir)
        let list = try store2.list()
        #expect(list.count == 1)
        #expect(list[0].displayName == "Persistent Device")
        #expect(list[0].id == peer.id)
    }

    // MARK: - update throws notFound

    @Test("update throws notFound for unknown peer")
    func updateNotFound() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)
        let peer = makePeer()

        #expect(throws: TrustedPeerStore.Error.notFound) {
            try store.update(peer)
        }
    }

    // MARK: - remove throws notFound

    @Test("remove throws notFound for unknown peer")
    func removeNotFound() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)

        #expect(throws: TrustedPeerStore.Error.notFound) {
            try store.remove(id: .generate())
        }
    }

    // MARK: - Missing file is not corruption

    @Test("Missing trusted-peers.json returns empty list without creating a .corrupt backup")
    func missingFileReturnsEmptyWithoutCorruptBackup() throws {
        // Use a directory that exists but has no peers file in it.
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)

        // list() on a never-written store must return [], not throw
        let list = try store.list()
        #expect(list.isEmpty, "Expected empty list when file has never been written")

        // Crucially: no .corrupt backup should be created
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backupFiles = contents.filter { $0.hasPrefix("trusted-peers.json.corrupt.") }
        #expect(backupFiles.isEmpty, "A missing file must NOT create a .corrupt backup; found: \(contents)")
    }

    @Test("Protocol v1 trusted peers are discarded and must be paired again")
    func protocolV1PeersAreDiscarded() throws {
        struct LegacyEnvelope: Encodable {
            let version: Int
            let peers: [TrustedPeer]
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacyPeer = makePeer(name: "Needs Re-pairing")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(LegacyEnvelope(version: 1, peers: [legacyPeer]))
            .write(to: dir.appendingPathComponent("trusted-peers.json"))

        let store = TrustedPeerStore(directory: dir)

        #expect(try store.list().isEmpty)
        #expect(try store.get(id: legacyPeer.id) == nil)

        let replacement = makePeer(name: "Paired with v2")
        try store.add(replacement)
        #expect(try store.list().map(\.id) == [replacement.id])
    }

    // MARK: - get(fingerprint:)

    @Test("get(fingerprint:) returns the matching peer when present")
    func getByFingerprintReturnsMatch() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)
        let alice = makePeer(name: "Alice")
        let bob = makePeer(name: "Bob")
        try store.add(alice)
        try store.add(bob)

        let fetched = try store.get(fingerprint: alice.fingerprint)
        #expect(fetched?.id == alice.id)
        #expect(fetched?.displayName == "Alice")
    }

    @Test("get(fingerprint:) returns nil for unknown fingerprint")
    func getByFingerprintReturnsNilForUnknown() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = TrustedPeerStore(directory: dir)
        try store.add(makePeer(name: "Alice"))

        let randomKeyBytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let randomFingerprint = RemoteIdentityFingerprint(
            of: try RemoteIdentityPublicKey(rawRepresentation: randomKeyBytes)
        )

        let fetched = try store.get(fingerprint: randomFingerprint)
        #expect(fetched == nil)
    }

    // MARK: - Corruption recovery

    @Test("Corrupt trusted-peers.json is backed up and list returns empty without throwing")
    func corruptFileIsBackedUpAndListReturnsEmpty() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Write a corrupt file directly
        let fileURL = dir.appendingPathComponent("trusted-peers.json")
        try "not json".data(using: .utf8)!.write(to: fileURL)

        let store = TrustedPeerStore(directory: dir)

        // list() should return empty, not throw
        let list = try store.list()
        #expect(list.isEmpty, "Expected empty list after corrupt file")

        // A backup file with .corrupt.<digits> suffix should exist
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backupFiles = contents.filter { $0.hasPrefix("trusted-peers.json.corrupt.") }
        #expect(!backupFiles.isEmpty, "Expected a backup file to exist; found: \(contents)")

        // add() should succeed; subsequent list() shows the added peer
        let peer = makePeer(name: "After Recovery")
        try store.add(peer)
        let afterRecovery = try store.list()
        #expect(afterRecovery.count == 1, "Expected one peer after recovery add")
        #expect(afterRecovery[0].displayName == "After Recovery")
    }

    @Test("@spec PERF-1.80: When TrustedPeerStore reads an unchanged store file, the application shall serve lookups from a stat(2)-validated in-memory cache without re-reading disk and shall immediately reload when the file changes externally.")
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
        let writer = TrustedPeerStore(directory: dir, readData: { url in
            writerReads.increment()
            return try Data(contentsOf: url)
        })
        let peerA = makePeer(name: "Peer A", pairedAt: Date(timeIntervalSince1970: 1_700_000_000))
        try writer.add(peerA)
        let readsAfterAdd = writerReads.count
        // Cached directly by _save; subsequent reads perform zero disk reads.
        #expect(try writer.get(id: peerA.id) == peerA)
        #expect(try writer.get(fingerprint: peerA.fingerprint)?.id == peerA.id)
        #expect(try writer.contains(fingerprint: peerA.fingerprint))
        #expect(try writer.list().map(\.id) == [peerA.id])
        #expect(writer.cachedGet(fingerprint: peerA.fingerprint) == .hit(peerA))
        #expect(writerReads.count == readsAfterAdd)

        // Fresh reader starts cold (.miss), reads once, then hits cache for all queries.
        let readerReads = Counter()
        let reader = TrustedPeerStore(directory: dir, readData: { url in
            readerReads.increment()
            return try Data(contentsOf: url)
        })
        #expect(reader.cachedGet(fingerprint: peerA.fingerprint) == .miss)
        #expect(try reader.get(id: peerA.id) == peerA)
        #expect(readerReads.count == 1)
        #expect(try reader.get(fingerprint: peerA.fingerprint)?.id == peerA.id)
        #expect(try reader.contains(fingerprint: peerA.fingerprint))
        #expect(try reader.list().count == 1)
        #expect(reader.cachedGet(fingerprint: peerA.fingerprint) == .hit(peerA))
        #expect(readerReads.count == 1)

        // External write via a separate store handle invalidates reader's stat stamp immediately.
        let external = TrustedPeerStore(directory: dir)
        let peerB = makePeer(name: "Peer B")
        try external.add(peerB)
        #expect(reader.cachedGet(fingerprint: peerB.fingerprint) == .miss)
        #expect(try reader.get(id: peerB.id)?.id == peerB.id)
        #expect(readerReads.count == 2)
        #expect(try reader.list().count == 2)
        #expect(readerReads.count == 2)

        // External removal invalidates cache again.
        try external.remove(id: peerA.id)
        #expect(try reader.get(id: peerA.id) == nil)
        #expect(readerReads.count == 3)
    }
}
