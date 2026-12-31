import Foundation
import GrafttyProtocol

/// Text of the Delete Worktree confirmation on Mac and mobile.
public struct WorktreeDeletionPrompt: Equatable, Sendable {
    static let maxListedFiles = 8
    static let maxGeneratedNames = 5
    static let maxProcessChoices = 6

    /// Detached processes that look alike, offered as one choice.
    public struct ProcessChoice: Equatable, Sendable {
        public let title: String
        public let processes: [DetachedProcess]
    }

    public let name: String
    public let hasRunningProcesses: Bool
    /// Nil when the files aren't known, as for a host that can't list them.
    public let ignoredFiles: WorktreeIgnoredFiles?
    public let detachedProcesses: [DetachedProcess]

    public init(name: String, hasRunningProcesses: Bool, preview: WorktreeDeletionPreview?) {
        self.name = name
        self.hasRunningProcesses = hasRunningProcesses
        ignoredFiles = preview?.ignoredFiles
        detachedProcesses = preview?.detachedProcesses ?? []
    }

    /// The row carries activity. Only its host can make the preview.
    public init(row: WorktreePanes, preview: WorktreeDeletionPreview? = nil) {
        self.init(name: row.displayName,
                  // An idle agent is still a process that the deletion ends.
                  hasRunningProcesses: row.state == .running
                      && (row.layout?.leaves.contains(where: \.isBusy) == true
                          || row.agents?.contains {
                              [.starting, .running, .waiting].contains(AgentAssignmentStatus(status: $0.status, processObservation: $0.processObservation))
                          } == true),
                  preview: preview)
    }

    /// A worktree on this Mac. Graftty unloads the terminals of worktrees that weren't
    /// viewed lately while their processes run on, so the row's agents count too.
    public init(name: String, localRow: WorktreePanes?, terminalNeedsConfirmation: Bool, preview: WorktreeDeletionPreview?) {
        self.init(name: name,
                  hasRunningProcesses: terminalNeedsConfirmation || localRow.map { Self(row: $0).hasRunningProcesses } == true,
                  preview: preview)
    }

    public var title: String { "Delete “\(name)”?" }

    public var message: String {
        var paragraphs = ["This will delete the worktree but not the branch."]
        if hasRunningProcesses {
            paragraphs.append("Processes are still running in its terminals. They will be stopped.")
        }
        if let ignoredFiles {
            let files = ignoredFiles.files
            if !files.isEmpty {
                var lines = ["These files are ignored by Git and will also be deleted:"] + files.prefix(Self.maxListedFiles)
                if files.count > Self.maxListedFiles { lines.append("… (\(files.count - Self.maxListedFiles) more)") }
                paragraphs.append(lines.joined(separator: "\n"))
            }
            let generated = ignoredFiles.generated
            if !generated.isEmpty {
                let more = generated.count - Self.maxGeneratedNames
                paragraphs.append("Build output and caches will be deleted too: "
                    + generated.prefix(Self.maxGeneratedNames).joined(separator: ", ") + (more > 0 ? " and \(more) more." : "."))
            }
        } else {
            paragraphs.append("Files ignored by Git, such as .env, will also be deleted.")
        }
        return paragraphs.joined(separator: "\n\n")
    }

    public static let processesHeading = "These background processes came from this worktree. Other work may be using them."

    /// `message` for a dialog that can only offer to end all of the processes or none.
    public var messageListingProcesses: String {
        guard !detachedProcesses.isEmpty else { return message }
        return message + "\n\n" + ([Self.processesHeading] + processChoices.map(\.title)).joined(separator: "\n")
    }

    public var processChoices: [ProcessChoice] {
        var titles: [String] = []
        var groups: [String: [DetachedProcess]] = [:]
        for process in detachedProcesses {
            let ports = process.ports.map(String.init).joined(separator: ", ")
            let title = process.name + (ports.isEmpty ? "" : " (port \(ports))")
            if groups[title] == nil { titles.append(title) }
            groups[title, default: []].append(process)
        }
        var choices = titles.map { title in
            let processes = groups[title] ?? []
            return ProcessChoice(title: processes.count > 1 ? "\(title) × \(processes.count)" : title, processes: processes)
        }
        if choices.count > Self.maxProcessChoices {
            let rest = choices[(Self.maxProcessChoices - 1)...].flatMap(\.processes)
            choices.replaceSubrange((Self.maxProcessChoices - 1)..., with: [.init(title: "\(rest.count) more", processes: rest)])
        }
        return choices
    }
}

public extension WorktreeDeletionPreview {
    /// Asks the worktree's host. Nil if it is too old to answer or doesn't answer in
    /// time, so the confirmation never waits on an unreachable host.
    @MainActor
    static func fetch(
        worktreeID: String, timeout: Duration = answerTimeout,
        send: @escaping @MainActor (WorktreeManagementRequest) async throws -> WorktreeManagementResponse
    ) async -> Self? {
        let (replies, reply) = AsyncStream.makeStream(of: Self?.self)
        let request = Task { @MainActor in
            guard case .deletionPreview(let preview)? = try? await send(.deletionPreview(worktreeID: worktreeID)) else {
                reply.yield(nil)
                return
            }
            reply.yield(preview)
        }
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            reply.yield(nil)
        }
        defer {
            request.cancel()
            deadline.cancel()
        }
        for await preview in replies { return preview }
        return nil
    }
}
