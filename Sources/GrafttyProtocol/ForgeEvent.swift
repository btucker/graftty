import Foundation

/// @spec CONTEXT-91
/// The application shall record each landmark in a worktree's pull request: when it was opened, each push to it, and when it was merged or closed.
public struct ForgeEvent: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable { case opened, pushed, merged, closed }

    public let id: UUID
    public let kind: Kind
    public let timestamp: Double
    public let number: Int
    public let title: String
    /// The head commit the event left the pull request at.
    public let commit: String?
    /// The latest check result for `commit`: pending, success or failure.
    public var checks: String?

    public init(id: UUID, kind: Kind, timestamp: Double, number: Int, title: String, commit: String?, checks: String?) {
        self.id = id; self.kind = kind; self.timestamp = timestamp; self.number = number
        self.title = title; self.commit = commit; self.checks = checks
    }

    public var shortCommit: String? { commit.map { String($0.prefix(7)) } }
    public var checksFailed: Bool { checks == "failure" }
}

/// What a poll saw of a worktree's pull request.
public struct ForgeObservation: Sendable, Equatable {
    public enum State: String, Codable, Sendable { case open, merged, closed }
    public let number: Int
    public let title: String
    public let state: State
    public let headSHA: String?
    /// Nil when the pull request has no checks.
    public let checks: String?

    public init(number: Int, title: String, state: State, headSHA: String?, checks: String?) {
        self.number = number; self.title = title; self.state = state; self.headSHA = headSHA; self.checks = checks
    }
}

extension WorktreeHistory {
    /// The pull request last seen, so the next poll can tell what changed.
    struct ForgeBaseline: Codable, Sendable, Hashable {
        var number: Int
        var state: ForgeObservation.State
        var headSHA: String?
    }

    static let forgeEventLimit = 64

    /// Records what changed since the last observation, and reports whether anything was stored.
    ///
    /// A pull request first seen while tracking was already under way has no known
    /// opening time, so it starts a baseline silently; one that appears after the
    /// worktree was seen without any is recorded as opened.
    @discardableResult
    public mutating func observeForge(_ observation: ForgeObservation?, at date: Date) -> Bool {
        guard let observation else {
            guard forgeBaseline != nil || forgeSawNoPullRequest != true else { return false }
            forgeBaseline = nil
            forgeSawNoPullRequest = true
            return true
        }
        let timestamp = date.timeIntervalSinceReferenceDate
        func event(_ kind: ForgeEvent.Kind) -> ForgeEvent {
            ForgeEvent(id: UUID(), kind: kind, timestamp: timestamp, number: observation.number, title: observation.title,
                       commit: observation.headSHA, checks: observation.checks)
        }
        var events = forgeEvents ?? []
        var changed = false
        if let baseline = forgeBaseline, baseline.number == observation.number {
            if let head = observation.headSHA, let previous = baseline.headSHA, head != previous {
                events.append(event(.pushed)); changed = true
            }
            if baseline.state != observation.state, observation.state != .open {
                events.append(event(observation.state == .merged ? .merged : .closed)); changed = true
            }
            // A push and the merge that follows it share a commit: both carry its latest result.
            if let head = observation.headSHA {
                for index in events.indices where events[index].number == observation.number
                    && events[index].commit == head && events[index].checks != observation.checks {
                    events[index].checks = observation.checks; changed = true
                }
            }
            if baseline.state != observation.state || (observation.headSHA != nil && baseline.headSHA != observation.headSHA) { changed = true }
        } else {
            if forgeSawNoPullRequest == true, observation.state == .open { events.append(event(.opened)) }
            changed = true
        }
        guard changed else { return false }
        forgeBaseline = .init(number: observation.number, state: observation.state,
                              headSHA: observation.headSHA ?? forgeBaseline?.headSHA)
        forgeSawNoPullRequest = false
        forgeEvents = events.isEmpty ? forgeEvents : Array(events.suffix(Self.forgeEventLimit))
        return true
    }
}
