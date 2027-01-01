import GrafttyProtocol
import SwiftUI

/// Context links use the current window's host-aware worktree selection.
public struct WorktreeContextActions {
    public let openWorktree: (String, WorktreePanes) -> Bool
    /// Scrolls the worktree's agent terminal to a timeline message. False when the
    /// pane is unavailable or the message is not in its loaded scrollback.
    public var revealInTerminal: (@MainActor (TerminalRevealRequest) async -> Bool)?
    /// Types an answer into the asking agent's pane on its host. Returns nil once
    /// the host accepts it, else the message to show; nil when this client can't answer.
    public let answerQuestion: (@MainActor (AttentionAnswer) async -> String?)?
    /// Live provider questions use the same host connection as Chat.
    public let questionChat: (@MainActor (WorktreePanes, String) -> AgentChatConnection?)?
    public var departureKey: String?
    public let dismissNotice: (@MainActor (WorktreePanes, SidebarAttentionOccurrence) async -> String?)?

    public init(openWorktree: @escaping (String, WorktreePanes) -> Bool,
                revealInTerminal: (@MainActor (TerminalRevealRequest) async -> Bool)? = nil,
                answerQuestion: (@MainActor (AttentionAnswer) async -> String?)? = nil,
                questionChat: (@MainActor (WorktreePanes, String) -> AgentChatConnection?)? = nil,
                departureKey: String? = nil,
                dismissNotice: (@MainActor (WorktreePanes, SidebarAttentionOccurrence) async -> String?)? = nil) {
        self.openWorktree = openWorktree
        self.revealInTerminal = revealInTerminal
        self.answerQuestion = answerQuestion
        self.questionChat = questionChat
        self.departureKey = departureKey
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

/// Cheap O(1) metadata describing a terminal's scrollback without reading or decompressing
/// historical pages.
public struct ScrollbackState: Sendable, Equatable {
    public let totalRows: Int
    public let viewportLength: Int
    public let columns: Int
    /// Monotonic generation incremented when history is discarded (eviction/pruning, erase, reset).
    /// Nil when the backend does not expose discard generations and callers must fall back to `firstRowText()`.
    public let historyDiscardGeneration: UInt64?
    /// Monotonic generation incremented when a width resize reflows history.
    public let historyReflowGeneration: UInt64?
    /// Monotonic generation incremented when history is prepended or replaced by a checkpoint.
    public let historyPrependGeneration: UInt64?
    /// Monotonic generation identifying the active screen (including primary/alternate switches).
    public let screenGeneration: UInt64?

    public init(totalRows: Int, viewportLength: Int, columns: Int,
                historyDiscardGeneration: UInt64? = nil,
                historyReflowGeneration: UInt64? = nil,
                historyPrependGeneration: UInt64? = nil,
                screenGeneration: UInt64? = nil) {
        self.totalRows = totalRows
        self.viewportLength = viewportLength
        self.columns = columns
        self.historyDiscardGeneration = historyDiscardGeneration
        self.historyReflowGeneration = historyReflowGeneration
        self.historyPrependGeneration = historyPrependGeneration
        self.screenGeneration = screenGeneration
    }

    /// True when rows above the previous active area are guaranteed unchanged and unshifted.
    public func isAppendOnlyContinuation(of previous: ScrollbackState) -> Bool {
        totalRows >= previous.totalRows
            && viewportLength == previous.viewportLength
            && columns == previous.columns
            && historyDiscardGeneration == previous.historyDiscardGeneration
            && historyReflowGeneration == previous.historyReflowGeneration
            && historyPrependGeneration == previous.historyPrependGeneration
            && screenGeneration == previous.screenGeneration
    }

    /// Returns a copy with an updated `totalRows` while preserving structural generations.
    func withTotalRows(_ totalRows: Int) -> ScrollbackState {
        ScrollbackState(
            totalRows: totalRows,
            viewportLength: viewportLength,
            columns: columns,
            historyDiscardGeneration: historyDiscardGeneration,
            historyReflowGeneration: historyReflowGeneration,
            historyPrependGeneration: historyPrependGeneration,
            screenGeneration: screenGeneration
        )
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
    /// Captures rows from `fromRow` (clamped to `[max(0, total - limit), total)`) to the end
    /// of scrollback, avoiding reads of older unchanged pages when supported.
    func captureScrollback(fromRow: Int, limit: Int) -> ScrollbackRowDecoder
    /// Cheap O(1) metadata describing the terminal's current scrollback state without reading
    /// historical pages, or nil when the backend cannot provide it.
    func scrollbackState() -> ScrollbackState?
    /// The oldest loaded row's text, read alone so it is cheap to poll; it changes
    /// when output at the scrollback limit evicts rows without changing the total.
    func firstRowText() -> String?
    /// Shows absolute row `row` at the top of the viewport, clamped to the scrollback.
    func scroll(toRow row: Int)
    /// Rows at the top of the viewport that lie behind floating controls.
    var coveredTopRows: Int { get }
}

extension TerminalScrollback {
    public var coveredTopRows: Int { 0 }

    public func captureScrollback(limit: Int) -> ScrollbackRowDecoder {
        let snapshot = scrollbackRows(limit: limit)
        return { snapshot }
    }

    public func captureScrollback(fromRow: Int, limit: Int) -> ScrollbackRowDecoder {
        captureScrollback(limit: limit)
    }

    public func scrollbackState() -> ScrollbackState? { nil }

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
        scroll(toRow: max(0, row - coveredTopRows))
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
