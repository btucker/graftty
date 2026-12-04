import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct AgentLifecycleEvent: Codable, Sendable {
    public let agentID: String
    public let assignmentID: UUID
    public let sessionID: PaneSessionID
    public let exitCode: Int
    public var recordedAt: Date?

    public init(agentID: String, assignmentID: UUID, sessionID: PaneSessionID, exitCode: Int) {
        self.agentID = agentID; self.assignmentID = assignmentID
        self.sessionID = sessionID; self.exitCode = exitCode
        self.recordedAt = Date()
    }
}

/// Provider exit survives a control-socket outage. Files retire only after state persistence.
public struct AgentLifecycleHandoff: Sendable {
    public let directory: URL
    public init(directory: URL) {
        self.directory = directory
    }

    public func publish(_ event: AgentLifecycleEvent) throws {
        try AttentionFileHandoff(rootDirectory: directory).ensureDirectory()
        try JSONEncoder().encode(event).write(to: directory.appendingPathComponent("\(UUID().uuidString).json"), options: .atomic)
    }

    /// The foreground shell publishes directly, even if its PATH or CLI override is unavailable.
    func shellExitReport(agentID: String, assignmentID: UUID, sessionID: PaneSessionID) throws -> String {
        try AttentionFileHandoff(rootDirectory: directory).ensureDirectory()
        struct Identity: Encodable {
            let agentID: String
            let assignmentID: UUID
            let sessionID: PaneSessionID
        }
        let identity = Identity(agentID: agentID, assignmentID: assignmentID, sessionID: sessionID)
        // Only the numeric exit status is dynamic. Encode all identity fields before shell quoting.
        let encoded = try JSONEncoder().encode(identity)
        let prefix = String(decoding: encoded.dropLast(), as: UTF8.self) + ",\"exitCode\":"
        let file = directory.appendingPathComponent(UUID().uuidString + ".json")
        let temporary = file.appendingPathExtension("pending")
        let quote = WorktreeAgentLaunchCommand.shellLiteral
        return "(umask 077; /usr/bin/printf '%s%s}\\n' \(quote(prefix)) \"$_graftty_exit\" > \(quote(temporary.path)) && /bin/mv -f \(quote(temporary.path)) \(quote(file.path)))"
    }

    // A host has one lifecycle directory. Keep only the last directory's index,
    // shared by periodic maintenance and targeted restart checks in this process.
    private static let io = DispatchQueue(label: "com.graftty.lifecycle-handoff", qos: .userInitiated)
    private static var index = PendingIndex()

    public func pending() throws -> [(URL, AgentLifecycleEvent)] {
        try Self.io.sync { try Self.index.pending(in: directory) }
    }

    func pendingForRecovery() async throws -> [(URL, AgentLifecycleEvent)] {
        try await withCheckedThrowingContinuation { continuation in
            Self.io.async {
                continuation.resume(with: Result { try Self.index.pending(in: directory) })
            }
        }
    }

    func retire(_ file: URL) async {
        await withCheckedContinuation { continuation in
            Self.io.async {
                try? FileManager.default.removeItem(at: file)
                continuation.resume()
            }
        }
    }

    struct PendingIndex {
        private var directory: URL?
        private var listingSignature: TeamFileSignature?
        private var files: [URL] = []
        private var events: [URL: (signature: TeamFileSignature, event: AgentLifecycleEvent)] = [:]

        mutating func pending(
            in directory: URL,
            list: (URL) throws -> [URL] = { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: []) },
            read: (URL) throws -> Data = { try Data(contentsOf: $0) }
        ) throws -> [(URL, AgentLifecycleEvent)] {
            // Changes within one clock tick can share timestamps. Only cache
            // signatures that were already stable when this scan started.
            let stableBefore = Int64(time(nil)) - 1
            guard let info = try AttentionFileHandoff(rootDirectory: directory).existingDirectoryInfo() else {
                self = Self()
                return []
            }
            let signature = TeamFileSignature(info)
            if self.directory != directory || signature != listingSignature {
                files = try list(directory).filter { $0.pathExtension == "json" }
                let retained = Set(files)
                events = events.filter { retained.contains($0.key) }
                self.directory = directory
                listingSignature = signature.modificationSeconds < stableBefore ? signature : nil
            }

            var pending: [(URL, AgentLifecycleEvent)] = []
            for file in files {
                var info = stat()
                guard lstat(file.path, &info) == 0 else {
                    if errno == ENOENT { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096 else {
                    try? FileManager.default.removeItem(at: file)
                    continue
                }
                let signature = TeamFileSignature(info)
                if let cached = events[file], cached.signature == signature {
                    pending.append((file, cached.event))
                    continue
                }
                guard let data = try? read(file),
                      var event = try? JSONDecoder().decode(AgentLifecycleEvent.self, from: data) else {
                    try? FileManager.default.removeItem(at: file)
                    continue
                }
                // Shell reports omit recordedAt. Preserve the write time across retries.
                if event.recordedAt == nil {
                    event.recordedAt = Date(timeIntervalSince1970: Double(signature.modificationSeconds)
                        + Double(signature.modificationNanoseconds) / 1_000_000_000)
                }
                if signature.modificationSeconds < stableBefore {
                    events[file] = (signature, event)
                } else {
                    events.removeValue(forKey: file)
                }
                pending.append((file, event))
            }
            return pending
        }
    }
}
