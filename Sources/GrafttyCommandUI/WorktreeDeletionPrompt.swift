import GrafttyProtocol

/// Text of the Delete Worktree confirmation on Mac and mobile.
public struct WorktreeDeletionPrompt: Equatable, Sendable {
    static let maxListedFiles = 8

    public let name: String
    public let hasRunningProcesses: Bool
    /// Nil when the files aren't known, as for a worktree on another host.
    public let ignoredFiles: [String]?

    public init(name: String, hasRunningProcesses: Bool, ignoredFiles: [String]?) {
        self.name = name
        self.hasRunningProcesses = hasRunningProcesses
        self.ignoredFiles = ignoredFiles
    }

    /// The row carries activity but no file list.
    public init(row: WorktreePanes) {
        self.init(name: row.displayName,
                  // An idle agent is still a process that the deletion ends.
                  hasRunningProcesses: row.state == .running
                      && (row.layout?.leaves.contains(where: \.isBusy) == true
                          || row.agents?.contains {
                              [.starting, .running, .waiting].contains(AgentAssignmentStatus(status: $0.status, processObservation: $0.processObservation))
                          } == true),
                  ignoredFiles: nil)
    }

    /// A worktree on this Mac. Graftty unloads the terminals of worktrees that weren't
    /// viewed lately while their processes run on, so the row's agents count too.
    public init(name: String, localRow: WorktreePanes?, terminalNeedsConfirmation: Bool, ignoredFiles: [String]?) {
        self.init(name: name,
                  hasRunningProcesses: terminalNeedsConfirmation || localRow.map { Self(row: $0).hasRunningProcesses } == true,
                  ignoredFiles: ignoredFiles)
    }

    public var title: String { "Delete “\(name)”?" }

    public var message: String {
        var paragraphs = ["This will delete the worktree but not the branch."]
        if hasRunningProcesses {
            paragraphs.append("Processes are still running in its terminals. They will be stopped.")
        }
        if let ignoredFiles {
            if !ignoredFiles.isEmpty {
                var lines = ["These files are ignored by Git and will also be deleted:"]
                    + ignoredFiles.prefix(Self.maxListedFiles)
                if ignoredFiles.count > Self.maxListedFiles {
                    lines.append("… (\(ignoredFiles.count - Self.maxListedFiles) more)")
                }
                paragraphs.append(lines.joined(separator: "\n"))
            }
        } else {
            paragraphs.append("Files ignored by Git, such as .env, will also be deleted.")
        }
        return paragraphs.joined(separator: "\n\n")
    }
}
