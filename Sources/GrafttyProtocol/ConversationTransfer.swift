import Foundation

public struct ConversationWorktree: Codable, Hashable, Sendable, Identifiable {
    public let path: String
    public let branch: String
    public let worktreeID: UUID?
    private let saved: Bool?
    public var isParentCopy: Bool { saved == true }
    public var id: String { isParentCopy ? "saved:" + path : path }
    public init(path: String, branch: String, worktreeID: UUID? = nil, isParentCopy: Bool = false) {
        self.path = path; self.branch = branch; self.worktreeID = worktreeID
        self.saved = isParentCopy ? true : nil
    }
}

public struct NativeConversation: Codable, Hashable, Sendable, Identifiable {
    public struct CopyProgress: Codable, Hashable, Sendable {
        public let received: Date
        public let sourceCommit: String
        public let writerActive: Bool?
        public let latestFailure: String?
        public init(received: Date, sourceCommit: String, writerActive: Bool?, latestFailure: String?) {
            self.received = received; self.sourceCommit = sourceCommit; self.writerActive = writerActive; self.latestFailure = latestFailure
        }
    }
    public var copyProgress: CopyProgress?
    public let provider: TeamHookRuntime
    public let sessionID: String?
    public let assignmentID: UUID?
    public let name: String
    /// An unrecognized runtime retained in an older or newer host's worktree history.
    public let recordedProvider: String?
    public let historyRecordID: String?
    public var providerLabel: String { recordedProvider ?? provider.displayName }
    public let primary: Bool
    public let issue: String?
    public var id: String {
        let identifier = sessionID ?? assignmentID?.uuidString ?? historyRecordID.map { "record:" + $0 } ?? name
        return (recordedProvider ?? provider.rawValue) + ":" + identifier
    }

    public init(provider: TeamHookRuntime, sessionID: String?, assignmentID: UUID?, name: String,
                primary: Bool = false, issue: String? = nil, recordedProvider: String? = nil, historyRecordID: String? = nil) {
        self.provider = provider; self.sessionID = sessionID; self.assignmentID = assignmentID
        self.recordedProvider = recordedProvider; self.historyRecordID = historyRecordID
        self.name = name; self.primary = primary; self.issue = issue
    }
}

/// Version 1 carries a native JSONL log. Version 2 also carries verified Claude subagent logs.
public struct ConversationSnapshot: Codable, Equatable, Sendable {
    public let version: Int
    public let conversation: NativeConversation
    public let sourcePath: String
    public let size: Int
    public let sha256: String
    public var handoffEpoch: UInt64?
    public var sourcePublicKey: RemoteIdentityPublicKey?
    public var destinationPublicKey: RemoteIdentityPublicKey?
    /// Outgoing SSH identity the source will use to retrieve subsequent backups.
    public var backupClientKey: RemoteIdentityPublicKey?
    public var sourceCommit: String?
    public var sourceSignature: Data?
    public var sourceWorktreeID: UUID?
    public var writerActive: Bool?
    public var containerConfigurationDigest: String?
    public let destinationID: UUID?
    public let resumeIssue: String?

    public init(conversation: NativeConversation, sourcePath: String, size: Int, sha256: String, destinationID: UUID? = nil, resumeIssue: String?, version: Int = 1) {
        self.version = version; self.conversation = conversation; self.sourcePath = sourcePath
        self.size = size; self.sha256 = sha256; self.destinationID = destinationID; self.resumeIssue = resumeIssue
    }
}

public struct DelegatedConversationWorktree: Codable, Equatable, Sendable {
    public let generation: UUID
    public let path: String
    public init(generation: UUID, path: String) { self.generation = generation; self.path = path }
}

public enum ConversationTransferAction: Codable, Equatable, Sendable {
    case delegations
    case waitForBackup
    case worktrees(repository: String, origin: String)
    case selectedInventory(ConversationWorktree)
    case inventory(path: String, generation: UUID? = nil)
    case branch(repository: String, name: String, commit: String)
    case exportBranch(path: String)
    case receiveBranch(repository: String, info: ProjectBundleInfo)
    case finishBranch(UUID)
    case destination(path: String, branch: String, commit: String)
    case export(path: String, conversation: String, destinationID: UUID?, fromOffset: Int? = nil, prefixSHA256: String? = nil)
    case handoff(path: String, conversation: String, destinationID: UUID, key: RemoteIdentityPublicKey, fromOffset: Int? = nil, prefixSHA256: String? = nil)
    case receive(path: String, commit: String, snapshot: ConversationSnapshot, fromOffset: Int? = nil, prefixSHA256: String? = nil)
    case install(UUID)
    case acceptHandoff(UUID, ConversationSnapshot)
    case resume(UUID)
}

public enum ConversationTransferReply: Codable, Equatable, Sendable {
    case delegations([DelegatedConversationWorktree])
    case worktrees([ConversationWorktree])
    case inventory(commit: String, rows: [NativeConversation])
    case destination(UUID)
    case target(UUID, RemoteIdentityPublicKey)
    case exported(UUID, ConversationSnapshot)
    /// Suffix-transfer variant of `.exported` returned only when the caller
    /// supplied `fromOffset` + `prefixSHA256` and the prefix matched.
    case exportedSuffix(UUID, ConversationSnapshot, fromOffset: Int)
    /// Suffix-transfer variant of `.started` returned only when the caller
    /// supplied `fromOffset` + `prefixSHA256` and the destination holds the
    /// matching prefix replica.
    case receivingSuffix(UUID, fromOffset: Int)
    case copied
    case resumed
    case pending(String)
}
