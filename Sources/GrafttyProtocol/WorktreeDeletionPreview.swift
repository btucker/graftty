import Foundation

/// A process that a worktree's terminals started and that no longer belongs to any
/// of them, such as a development server. Deleting the worktree leaves it running
/// unless the user chooses to end it, because a shared service looks the same.
public struct DetachedProcess: Codable, Hashable, Sendable {
    public let pid: Int32
    /// Microseconds since 1970. Tells this process from a later one with its PID.
    public let startTime: Int64
    /// The program and its script, never its other arguments, which can hold secrets.
    public let name: String
    public let ports: [Int]

    public init(pid: Int32, startTime: Int64, name: String, ports: [Int] = []) {
        self.pid = pid
        self.startTime = startTime
        self.name = name
        self.ports = ports
    }

    enum CodingKeys: String, CodingKey {
        case pid, name, ports
        case startTime = "start_time"
    }

    public func isSameProcess(as other: Self) -> Bool {
        pid == other.pid && startTime == other.startTime
    }
}

/// What `git worktree remove` deletes without refusing, sorted by whether losing it matters.
public struct WorktreeIgnoredFiles: Codable, Equatable, Sendable {
    /// Paths relative to the worktree, files before directories.
    public var files: [String]
    /// Names of build output and caches, which tools make again. Each appears once.
    public var generated: [String]

    public init(files: [String] = [], generated: [String] = []) {
        self.files = files
        self.generated = generated
    }
}

/// What the Delete Worktree confirmation can only learn from the worktree's host.
public struct WorktreeDeletionPreview: Codable, Equatable, Sendable {
    /// How long the confirmation waits for a host to answer.
    public static let answerTimeout: Duration = .seconds(2)

    /// Nil when Git failed or took too long to answer.
    public var ignoredFiles: WorktreeIgnoredFiles?
    public var detachedProcesses: [DetachedProcess]

    public init(ignoredFiles: WorktreeIgnoredFiles? = nil, detachedProcesses: [DetachedProcess] = []) {
        self.ignoredFiles = ignoredFiles
        self.detachedProcesses = detachedProcesses
    }
}
