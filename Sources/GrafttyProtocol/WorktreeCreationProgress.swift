import Foundation

/// A bounded diagnostic record, shared by local rows, paired clients, and CLI status.
public struct WorktreeCreationProgress: Codable, Sendable, Hashable {
    public enum Phase: String, Codable, Sendable {
        case preparing, git, startingPane, ready, failed, interrupted
    }

    public static let maximumOutputBytes = 32 * 1024
    public var operationID: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var phase: Phase = .preparing
    public var output = ""
    public var outputTruncated = false
    public var error: String?

    public init(operationID: String = UUID().uuidString.lowercased(), startedAt: Date = Date()) {
        self.operationID = operationID
        self.startedAt = startedAt
    }

    public var isPending: Bool { phase == .preparing || phase == .git || phase == .startingPane }

    public func showsInSidebar(at now: Date, isRunning: Bool = false) -> Bool {
        if phase == .ready { return now.timeIntervalSince(finishedAt ?? startedAt) < 60 }
        return showsInTerminalArea(isRunning: isRunning)
    }

    /// Pending creation occupies the terminal area. A terminal explicitly
    /// opened after failure or interruption takes precedence over diagnostics.
    public func showsInTerminalArea(isRunning: Bool) -> Bool {
        isPending || (phase != .ready && !isRunning)
    }

    /// The notice a worktree shows when an agent's launch fails.
    public static func launchFailureNotice(provider: String) -> String { provider + launchFailureSuffix }
    public static func isLaunchFailureNotice(_ text: String) -> Bool { text.hasSuffix(launchFailureSuffix) }
    private static let launchFailureSuffix = " could not start"

    /// The status a sidebar row shows, or nil when an agent's failed launch replaces it.
    /// The launch notice reports the failure, so a creation failure isn't stated beside it.
    public func sidebarStatus(launchFailed: Bool, hasNotice: Bool) -> Self? {
        guard launchFailed, !isPending, phase == .ready || hasNotice else { return self }
        return nil
    }

    public var label: String {
        switch phase {
        case .preparing: "Preparing worktree"
        case .git: "Git running"
        case .startingPane: "Starting pane"
        case .ready: "Creation complete"
        case .failed: "Creation failed"
        case .interrupted: "Creation interrupted"
        }
    }

    public static let interruptionMessage = "The host restarted before creation finished. Git may still be running. Check Git before reopening a pane manually."

    public func elapsed(at now: Date = Date()) -> TimeInterval {
        max(0, (finishedAt ?? now).timeIntervalSince(startedAt))
    }

    /// Surfaces place the captured output above or below this text, so it names no position.
    public static let outputFailureSummary = "Git reported an error. The captured output has the details."

    public mutating func transition(to phase: Phase, error: String? = nil, now: Date = Date()) {
        self.phase = phase
        self.error = error.map(Self.plainText)
        // Git's error text is the output already captured; a shortened copy ends in an ellipsis.
        if phase == .failed, let reported = self.error?.trimmingCharacters(in: .whitespacesAndNewlines), !reported.isEmpty,
           output.contains(String(reported.prefix(256)).trimmingCharacters(in: CharacterSet(charactersIn: ".…"))) {
            self.error = Self.outputFailureSummary
        }
        if !isPending { finishedAt = now }
    }

    /// Diagnostics are text, never instructions to a terminal emulator.
    public static func plainText(_ text: String) -> String {
        let withoutOSC = text.replacingOccurrences(of: "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)",
            with: "", options: .regularExpression)
        let withoutCSI = withoutOSC.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]",
            with: "", options: .regularExpression)
        // Progress meters redraw one line with carriage returns; each update reads as its own line.
        let lines = withoutCSI.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let scalars = lines.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t"
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// Used only when loading host persistence, never when decoding a live snapshot.
    public mutating func interruptAfterRestart(now: Date = Date()) {
        guard isPending else { return }
        transition(to: .interrupted, error: Self.interruptionMessage, now: now)
    }
}
