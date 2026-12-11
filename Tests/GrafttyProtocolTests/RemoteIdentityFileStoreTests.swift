import Foundation
#if os(iOS)
import Security
#endif
import Testing
@testable import GrafttyProtocol
import GrafttyTestSupport

@Suite("RemoteIdentityFileStore")
struct RemoteIdentityFileStoreTests {
    private enum DeviceFile: RemoteIdentityFileLocation {
        static let fileName = "device-id.json"
    }

    // An isolated production location exercises platform selection without touching app identities.
    private enum PlatformIdentity: RemoteIdentityFileLocation {
        static let fileName = "test-identity-" + UUID().uuidString + ".json"
        static let defaultDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    @Test("@spec PERSIST-5.24: When persisting an SSH identity in the default location, the application shall use the device-only after-first-unlock Keychain on iOS and an owner-only identity file on macOS and Linux.")
    func platformStorage() throws {
        let directory = PlatformIdentity.defaultDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RemoteIdentityKeyStore<PlatformIdentity>(directory: directory)
        defer { try? store.reset() }
        let file = directory.appendingPathComponent(PlatformIdentity.fileName)
        let key = try store.loadOrGenerateAndPersist()
        #expect(try store.load()?.rawRepresentation == key.rawRepresentation)
        #if os(iOS)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.quotably.graftty.ssh-identity",
            kSecAttrAccount as String: PlatformIdentity.fileName,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        #expect(status == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #else
        #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #endif
    }

    private final class TestKeychain: IdentityKeychain, @unchecked Sendable {
        var bytes: Data?
        var rejectReadsAfterInsert = false
        func read() throws -> Data? {
            if rejectReadsAfterInsert, bytes != nil { throw CocoaError(.fileReadNoPermission) }
            return bytes
        }
        func insert(_ value: Data) throws -> Bool {
            guard bytes == nil else { return false }
            bytes = value
            return true
        }
        func update(_ value: Data) throws { bytes = value }
        func remove() throws { bytes = nil }
    }

    @Test("@spec PERSIST-5.23: When migrating a legacy SSH identity to Keychain, the application shall preserve the original key and delete its plaintext file only after reading back the same key.")
    func verifiedMigration() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = RemoteIdentityKeyStore<DeviceFile>(directory: dir)
        let original = try legacy.generateAndPersist()
        let keychain = TestKeychain()
        let migrating = RemoteIdentityKeyStore<DeviceFile>(directory: dir, keychain: keychain)
        keychain.rejectReadsAfterInsert = true
        #expect(throws: CocoaError(.fileReadNoPermission)) { try migrating.loadOrGenerateAndPersist() }
        #expect(try legacy.load()?.rawRepresentation == original.rawRepresentation)
        keychain.rejectReadsAfterInsert = false
        #expect(try migrating.load()?.rawRepresentation == original.rawRepresentation)
        #expect(try legacy.load() == nil)
        #expect(try migrating.loadOrGenerateAndPersist().rawRepresentation == original.rawRepresentation)
        let replacement = try migrating.generateAndPersist()
        #expect(replacement.rawRepresentation != original.rawRepresentation)
        #expect(try migrating.load()?.rawRepresentation == replacement.rawRepresentation)
        try migrating.reset()
        #expect(try migrating.load() == nil)
    }

    @Test("A legacy key created by a downgraded app migrates on the next upgrade")
    func migrateAfterDowngrade() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = RemoteIdentityKeyStore<DeviceFile>(directory: dir)
        let keychain = TestKeychain()
        let secured = RemoteIdentityKeyStore<DeviceFile>(directory: dir, keychain: keychain)
        let first = try secured.loadOrGenerateAndPersist()
        let other = try file.generateAndPersist()
        #expect(first.rawRepresentation != other.rawRepresentation)
        #expect(try secured.load()?.rawRepresentation == other.rawRepresentation)
        #expect(keychain.bytes == other.rawRepresentation)
        #expect(try file.load() == nil)
    }

    @Test("@spec PERSIST-5.25: When a new iOS installation has no legacy identity, the application shall generate a fresh SSH identity before pairing with a new device ID.")
    func reinstallDoesNotReuseKey() throws {
        let first = try makeTempDir()
        let second = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let keychain = TestKeychain()
        let previous = try RemoteIdentityKeyStore<DeviceFile>(directory: first, keychain: keychain)
            .loadOrGenerateAndPersist()
        let reinstalled = RemoteIdentityKeyStore<DeviceFile>(directory: second, keychain: keychain)
        #expect(try reinstalled.load() == nil)
        let new = try reinstalled.loadOrGenerateAndPersist()
        #expect(new.rawRepresentation != previous.rawRepresentation)
        #expect(try reinstalled.load()?.rawRepresentation == new.rawRepresentation)
        keychain.bytes = Data([0])
        let recovered = try reinstalled.loadOrGenerateAndPersist()
        #expect(keychain.bytes == recovered.rawRepresentation)
    }

    @Test("File-backed identities tighten legacy permissions and accept a custom directory alias")
    func repairsFileBackedIdentity() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Remote")
        let alias = root.appendingPathComponent("alias")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: alias, withDestinationURL: directory)
        let key = try RemoteIdentityKeyStore<DeviceFile>(directory: alias).generateAndPersist()
        let file = directory.appendingPathComponent(DeviceFile.fileName)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let loaded = try RemoteIdentityKeyStore<DeviceFile>(directory: directory).load()
        #expect(loaded?.rawRepresentation == key.rawRepresentation)
        #expect(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test("An owner can load a known identity from a private search-only directory")
    func searchOnlyDirectory() throws {
        let directory = try makeTempDir()
        let fm = FileManager.default
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? fm.removeItem(at: directory)
        }
        let store = RemoteIdentityKeyStore<DeviceFile>(directory: directory)
        let key = try store.generateAndPersist()
        try fm.setAttributes([.posixPermissions: 0o100], ofItemAtPath: directory.path)
        #expect(try store.load()?.rawRepresentation == key.rawRepresentation)
        #expect(try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o100)
    }

    @Test("@spec PERSIST-5.8: If a remote device ID file cannot be read for a reason other than absence or malformed contents, then the application shall throw the read error and preserve the persisted identity.")
    func unreadableDeviceIDIsPreserved() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RemoteDeviceIDStore<DeviceFile>(directory: dir)
        let original = try store.loadOrGenerateAndPersist()
        let url = dir.appendingPathComponent(DeviceFile.fileName)
        let bytes = try Data(contentsOf: url)
        // Inject the read failure so this also exercises EACCES when Linux CI runs as root.
        let denied = RemoteDeviceIDStore<DeviceFile>(directory: dir, readData: { _ in
            throw CocoaError(.fileReadNoPermission)
        })
        #expect(throws: CocoaError(.fileReadNoPermission)) { try denied.loadOrGenerateAndPersist() }

        #expect(try Data(contentsOf: url) == bytes)
        #expect(try store.loadOrGenerateAndPersist() == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [DeviceFile.fileName])
    }
}
