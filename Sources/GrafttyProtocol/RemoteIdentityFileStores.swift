#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if os(iOS)
import Security
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Shares transaction locks across store instances without retaining unused paths.
private final class RemoteIdentityFileLocks: @unchecked Sendable {
    static let shared = RemoteIdentityFileLocks()

    private struct Entry {
        weak var lock: NSLock?
    }

    private let registryLock = NSLock()
    private var entries: [String: Entry] = [:]

    func lock(for fileURL: URL) -> NSLock {
        // Atomic writes replace the leaf itself, so never follow its symlink.
        // Resolve the nearest existing parent even before first-run directories
        // exist; Foundation does not resolve aliases through a missing leaf.
        var directory = fileURL.deletingLastPathComponent().standardizedFileURL
        var components = [fileURL.lastPathComponent]
        while directory.path != "/", !FileManager.default.fileExists(atPath: directory.path) {
            components.append(directory.lastPathComponent)
            directory.deleteLastPathComponent()
        }
        let canonicalDirectory = directory.resolvingSymlinksInPath()
        let path = components.reversed().reduce(canonicalDirectory) { $0.appendingPathComponent($1) }.path
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = entries[path]?.lock { return existing }
        entries = entries.filter { $0.value.lock != nil }
        let lock = NSLock()
        entries[path] = Entry(lock: lock)
        return lock
    }
}

// MARK: - RemoteIdentityFileLocation

/// Names one role's remote-identity file: host vs client, key vs device ID.
/// Conformers are caseless enums; the stores below are specialised on them
/// (`HostIdentityStore = RemoteIdentityKeyStore<HostIdentityFile>`), so each
/// role keeps its own type, file name, and production directory.
public protocol RemoteIdentityFileLocation {
    static var fileName: String { get }
    /// The production default storage directory.
    static var defaultDirectory: URL { get }
}

extension RemoteIdentityFileLocation {
    /// `Application Support/Graftty/Remote`, shared by the remote-identity
    /// stores that do not override it.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Graftty")
            .appendingPathComponent("Remote")
    }
}

// MARK: - RemoteIdentityKeyStore

protocol IdentityKeychain: Sendable {
    func read() throws -> Data?
    func insert(_ value: Data) throws -> Bool
    func update(_ value: Data) throws
    func remove() throws
}

#if os(iOS)
private struct AppleIdentityKeychain: IdentityKeychain {
    let account: String
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.quotably.graftty.ssh-identity",
         kSecAttrAccount as String: account,
         kSecUseDataProtectionKeychain as String: true]
    }

    func read() throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let bytes = value as? Data else { throw CocoaError(.coderInvalidValue) }
        return bytes
    }

    private func attributes(_ value: Data) -> [String: Any] {
        [kSecValueData as String: value,
         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    }

    func insert(_ value: Data) throws -> Bool {
        let item = query.merging(attributes(value)) { _, new in new }
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        try check(status)
        return true
    }

    func update(_ value: Data) throws {
        try check(SecItemUpdate(query as CFDictionary, attributes(value) as CFDictionary))
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
#endif

/// Uses Keychain for the production iOS identity. The Mac app and CLI share a private file.
public final class RemoteIdentityKeyStore<Location: RemoteIdentityFileLocation>: @unchecked Sendable {

    /// Encodes/decodes the raw private-key bytes to/from JSON, plus a
    /// schema version so legacy formats are detected and rejected by the
    /// corruption-recovery path.
    private struct StoredKey: Codable {
        let version: Int
        let privateKeyData: Data
    }

    private static var currentVersion: Int { 2 }

    private let file: JSONFileStore<StoredKey>
    private let keychain: (any IdentityKeychain)?
    let lock: NSLock

    public convenience init(directory: URL) {
        #if os(iOS)
        if directory.standardizedFileURL.resolvingSymlinksInPath().path
            == Location.defaultDirectory.standardizedFileURL.resolvingSymlinksInPath().path {
            self.init(directory: directory, keychain: AppleIdentityKeychain(account: Location.fileName))
            return
        }
        #endif
        self.init(directory: directory, keychain: nil)
    }

    init(
        directory: URL,
        keychain: (any IdentityKeychain)? = nil,
        readData: @escaping @Sendable (URL) throws -> Data = { try PrivateFile.read(from: $0) },
        moveCorruptFile: @escaping @Sendable (URL, URL) throws -> Void = {
            try FileManager.default.moveItem(at: $0, to: $1)
        }
    ) {
        self.keychain = keychain
        // A caller may select a custom identity directory through a symlink.
        let fileURL = directory.resolvingSymlinksInPath().appendingPathComponent(Location.fileName)
        lock = RemoteIdentityFileLocks.shared.lock(for: fileURL)
        var file = JSONFileStore<StoredKey>(
            fileURL: fileURL,
            ownsDirectory: true,
            backupNaming: .dashSeconds,
            readData: readData
        )
        file.moveItem = moveCorruptFile
        self.file = file
    }

    public static var defaultDirectory: URL { Location.defaultDirectory }

    /// Loads the persisted private key, returning `nil` if no key has been
    /// stored yet or the stored record is from a previous schema.
    public func load() throws -> Curve25519.Signing.PrivateKey? {
        try transaction { try _load() }
    }

    /// Generates a replacement even when a valid previous identity exists.
    public func generateAndPersist() throws -> Curve25519.Signing.PrivateKey {
        try transaction {
            if let keychain, try _load() != nil {
                let key = Curve25519.Signing.PrivateKey()
                try keychain.update(key.rawRepresentation)
                return key
            }
            return try _generateAndPersist()
        }
    }

    public func loadOrGenerateAndPersist() throws -> Curve25519.Signing.PrivateKey {
        try transaction { try _load() ?? _generateAndPersist() }
    }

    public func reset() throws {
        try transaction {
            // Remove plaintext first so a failed reset cannot resurrect an old key.
            if unlink(file.fileURL.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try keychain?.remove()
        }
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        // Serialize migration with rotation or reset across processes using the same Keychain item.
        guard keychain != nil else { return try body() }
        let directory = file.fileURL.deletingLastPathComponent()
        try PrivateFile.ensureDirectory(at: directory)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try body()
    }

    /// Returns the public key derived from the persisted private key, or
    /// `nil` if no key is stored.
    public func currentPublicKey() throws -> RemoteIdentityPublicKey? {
        guard let key = try load() else {
            return nil
        }
        return try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
    }

    // MARK: Private (call only while holding `lock`)

    private func _load() throws -> Curve25519.Signing.PrivateKey? {
        guard let keychain else { return try _loadFile() }
        var existing = try keychain.read()
        let legacy = try _loadFile()
        // The app container and its device ID disappear on reinstall. A Keychain
        // item can survive, but presenting it with a new ID breaks host pairing.
        let marker = file.fileURL.appendingPathExtension("installation")
        do {
            _ = try PrivateFile.read(from: marker)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            if legacy == nil, existing != nil {
                try keychain.remove()
                existing = nil
            }
            try PrivateFile.write(Data(), to: marker, createsDirectory: false)
        }
        guard let legacy else {
            guard let existing else { return nil }
            do {
                return try Curve25519.Signing.PrivateKey(rawRepresentation: existing)
            } catch is CryptoKitError {
                try keychain.remove()
                return nil
            }
        }
        // A downgraded app may have paired hosts with a fresh file-backed key.
        // Migrate that active identity just as on the initial upgrade.
        if existing != legacy.rawRepresentation {
            if existing == nil {
                _ = try keychain.insert(legacy.rawRepresentation)
            } else {
                try keychain.update(legacy.rawRepresentation)
            }
            guard try keychain.read() == legacy.rawRepresentation else { throw IdentityMigrationError.conflictingKey }
        }
        if unlink(file.fileURL.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return legacy
    }

    private func _loadFile() throws -> Curve25519.Signing.PrivateKey? {
        do {
            guard let stored = try file.load() else {
                return nil
            }
            guard stored.version == Self.currentVersion else {
                try file.moveAsideCorruptFile()
                return nil
            }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: stored.privateKeyData)
        } catch is DecodingError, is CryptoKitError {
            // Legacy schemas (no `version` field) decode-fail here; treat as corrupt.
            // CryptoKitError covers byte-level corruption inside a structurally valid record.
            try file.moveAsideCorruptFile()
            return nil
        }
    }

    private func _generateAndPersist() throws -> Curve25519.Signing.PrivateKey {
        let key = Curve25519.Signing.PrivateKey()
        if let keychain {
            if try keychain.insert(key.rawRepresentation) { return key }
            guard let existing = try keychain.read() else { throw IdentityMigrationError.conflictingKey }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: existing)
        }
        try file.save(StoredKey(version: Self.currentVersion, privateKeyData: key.rawRepresentation))
        return key
    }
}

private enum IdentityMigrationError: LocalizedError {
    case conflictingKey
    var errorDescription: String? { "The SSH identity in Keychain differs from the identity being saved." }
}

// MARK: - RemoteDeviceIDStore

/// Persists one role's stable `RemoteDeviceID` so pairing payloads and
/// peer records identify the same device across launches.
///
/// The ID is stored in a JSON file (`Location.fileName`) inside the given
/// directory, alongside a schema version. Every access in this process is
/// serialised through an `NSLock` shared by the canonical file path. Read
/// failures throw so a temporarily inaccessible identity is preserved; a
/// corrupt or foreign-schema file is first moved aside to
/// `<name>.corrupt-<seconds>` before generating a replacement.
public final class RemoteDeviceIDStore<Location: RemoteIdentityFileLocation>: @unchecked Sendable {

    private struct StoredID: Codable {
        let version: Int
        let deviceID: RemoteDeviceID
    }

    private static var currentVersion: Int { 1 }

    private let file: JSONFileStore<StoredID>
    private let readData: @Sendable (URL) throws -> Data
    let lock: NSLock

    public convenience init(directory: URL) {
        self.init(directory: directory, readData: { try Data(contentsOf: $0) })
    }

    init(
        directory: URL,
        readData: @escaping @Sendable (URL) throws -> Data,
        moveCorruptFile: @escaping @Sendable (URL, URL) throws -> Void = {
            try FileManager.default.moveItem(at: $0, to: $1)
        }
    ) {
        self.readData = readData
        let fileURL = directory.appendingPathComponent(Location.fileName)
        lock = RemoteIdentityFileLocks.shared.lock(for: fileURL)
        var file = JSONFileStore<StoredID>(
            fileURL: fileURL,
            backupNaming: .dashSeconds
        )
        file.moveItem = moveCorruptFile
        self.file = file
    }

    public static var defaultDirectory: URL { Location.defaultDirectory }

    /// Loads the persisted `RemoteDeviceID`, or generates + persists one.
    public func loadOrGenerateAndPersist() throws -> RemoteDeviceID {
        lock.lock()
        defer { lock.unlock() }
        if let existing = try _load() {
            return existing
        }
        let id = RemoteDeviceID.generate()
        try file.save(StoredID(version: Self.currentVersion, deviceID: id))
        return id
    }

    // MARK: Private (call only while holding `lock`)

    private func _load() throws -> RemoteDeviceID? {
        do {
            guard let stored = try file.load(readData: readData) else {
                return nil
            }
            guard stored.version == Self.currentVersion, !stored.deviceID.value.isEmpty else {
                try file.moveAsideCorruptFile()
                return nil
            }
            return stored.deviceID
        } catch is DecodingError {
            try file.moveAsideCorruptFile()
            return nil
        }
    }
}
