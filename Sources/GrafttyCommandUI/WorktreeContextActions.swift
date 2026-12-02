import GrafttyProtocol
import SwiftUI

/// Context links use the current window's host-aware worktree selection.
public struct WorktreeContextActions {
    public let openWorktree: (String, WorktreePanes) -> Bool
    /// Scrolls the worktree's agent terminal to a timeline message. False when the
    /// pane is unavailable or the message is not in its loaded scrollback.
    public let revealInTerminal: (@MainActor (TerminalRevealRequest) async -> Bool)?
    /// Types an answer into the asking agent's pane on its host. Returns nil once
    /// the host accepts it, else the message to show; nil when this client can't answer.
    public let answerQuestion: (@MainActor (AttentionAnswer) async -> String?)?
    public let dismissNotice: (@MainActor (WorktreePanes, SidebarAttentionOccurrence) async -> String?)?

    public init(openWorktree: @escaping (String, WorktreePanes) -> Bool,
                revealInTerminal: (@MainActor (TerminalRevealRequest) async -> Bool)? = nil,
                answerQuestion: (@MainActor (AttentionAnswer) async -> String?)? = nil,
                dismissNotice: (@MainActor (WorktreePanes, SidebarAttentionOccurrence) async -> String?)? = nil) {
        self.openWorktree = openWorktree
        self.revealInTerminal = revealInTerminal
        self.answerQuestion = answerQuestion
        self.dismissNotice = dismissNotice
    }

    /// A path from another Mac must never select a same-named local worktree.
    public static func target(_ path: String, source: WorktreePanes, rows: [WorktreePanes]) -> WorktreePanes? {
        let matches = rows.filter { $0.path == path && $0.origin?.deviceID == source.origin?.deviceID }
        guard matches.count == 1, let row = matches.first, row.state.hasOnDiskWorktree else { return nil }
        return row
    }

    public enum Failure: Error, Equatable { case unavailable, notReady }

    @MainActor public static func resolve(_ path: String, source: WorktreePanes,
        fetch: @MainActor () async throws -> [WorktreePanes], reopen: @MainActor (String) async throws -> Void,
        isCurrent: @MainActor () -> Bool,
        pause: @MainActor () async throws -> Void = WorktreeLayoutAwait.pauseBetweenSnapshots
    ) async throws -> (worktree: WorktreePanes, rows: [WorktreePanes]) {
        @MainActor func checkCurrent() throws {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
        }
        try checkCurrent()
        var rows = try await fetch()
        try checkCurrent()
        guard let original = target(path, source: source, rows: rows) else { throw Failure.unavailable }
        if original.state == .closed {
            try await reopen(original.path)
            try checkCurrent()
            rows = try await fetch()
        }
        let ready = try await WorktreeLayoutAwait.poll(rows: rows, fetch: fetch, checkCurrent: checkCurrent,
                                                       pause: pause) { rows -> (worktree: WorktreePanes, rows: [WorktreePanes])? in
            guard let row = target(path, source: source, rows: rows) else { throw Failure.unavailable }
            return row.state == .running && row.layout?.leaves.isEmpty == false ? (row, rows) : nil
        }
        guard let ready else { throw Failure.notReady }
        return ready
    }
}

/// A timeline message to show in a worktree's agent terminal.
public struct TerminalRevealRequest: Equatable {
    public let worktree: WorktreePanes
    /// The agent pane's session name.
    public let paneID: String
    public let eventID: String
    /// Every human input and peer message in the timeline, oldest first, so duplicate
    /// rows resolve the same way for every message.
    public let messages: [ScrollbackMap.Message]

    public init(worktree: WorktreePanes, paneID: String, eventID: String, messages: [ScrollbackMap.Message]) {
        self.worktree = worktree; self.paneID = paneID; self.eventID = eventID; self.messages = messages
    }
}

/// Decodes owned row data after the caller has finished accessing the native surface.
public typealias ScrollbackRowDecoder = @Sendable () -> ScrollbackRows?

/// A terminal whose scrollback can be read and scrolled by absolute row.
/// Mac surfaces and mobile panes conform; the scrollback map overlay builds on it.
@MainActor
public protocol TerminalScrollback: AnyObject {
    /// The newest `limit` rows already loaded, or nil when the terminal has no surface.
    func scrollbackRows(limit: Int) -> ScrollbackRows?
    /// Captures a snapshot whose decoder can run away from the UI thread.
    func captureScrollback(limit: Int) -> ScrollbackRowDecoder
    /// The oldest loaded row's text, read alone so it is cheap to poll; it changes
    /// when output at the scrollback limit evicts rows without changing the total.
    func firstRowText() -> String?
    /// Shows absolute row `row` at the top of the viewport, clamped to the scrollback.
    func scroll(toRow row: Int)
}

extension TerminalScrollback {
    public func captureScrollback(limit: Int) -> ScrollbackRowDecoder {
        let snapshot = scrollbackRows(limit: limit)
        return { snapshot }
    }

    /// Captures the native rows while the surface is alive, then decodes and matches them off main.
    public func scrollbackMap(for messages: [ScrollbackMap.Message]) async -> ScrollbackMap? {
        let decode = captureScrollback(limit: ScrollbackMap.readLimit)
        let worker = Task.detached(priority: .userInitiated) { () -> ScrollbackMap? in
            guard !Task.isCancelled, let rows = decode(), !Task.isCancelled else { return nil }
            return ScrollbackMap.locate(messages, in: rows)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: { worker.cancel() }
    }

    /// Scrolls to the message's row; false when it is not in the loaded scrollback.
    public func reveal(eventID: String, messages: [ScrollbackMap.Message]) async -> Bool {
        guard let row = await scrollbackMap(for: messages)?.row(for: eventID) else { return false }
        scroll(toRow: row)
        return true
    }
}

private struct WorktreeContextActionsKey: EnvironmentKey {
    static let defaultValue: WorktreeContextActions? = nil
}

extension EnvironmentValues {
    public var worktreeContextActions: WorktreeContextActions? {
        get { self[WorktreeContextActionsKey.self] }
        set { self[WorktreeContextActionsKey.self] = newValue }
    }
}
