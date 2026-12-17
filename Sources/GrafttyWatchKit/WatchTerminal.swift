import Foundation
import Observation

public struct WatchTerminalTarget: Codable, Sendable, Equatable, Identifiable {
    public var hostID: UUID
    public var worktreeID: String
    public var paneID: String
    public var project: String
    public var worktree: String
    public var host: String
    public var title: String
    public var resourceID: String?
    public var id: String { resourceID ?? hostID.uuidString + ":" + worktreeID + ":" + paneID }

    public init(hostID: UUID, worktreeID: String, paneID: String, project: String, worktree: String, host: String, title: String, resourceID: String? = nil) {
        self.hostID = hostID; self.worktreeID = worktreeID; self.paneID = paneID
        self.project = project; self.worktree = worktree; self.host = host; self.title = title
        self.resourceID = resourceID
    }
}

public struct WatchTerminalFrame: Codable, Sendable, Equatable {
    public var targetID: String
    public var text: String
    public var capturedAt: Date
    public init(targetID: String, text: String, capturedAt: Date = .now) {
        self.targetID = targetID; self.text = text; self.capturedAt = capturedAt
    }
}

@Observable @MainActor
public final class WatchTerminalModel {
    public let target: WatchTerminalTarget
    public private(set) var frame: WatchTerminalFrame?
    public private(set) var isLoading = false
    public private(set) var error: String?
    private var generation = 0
    @ObservationIgnored private var waitingRead: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var unchangedReads = 0
    @ObservationIgnored public private(set) var refreshDelay: Duration = .seconds(3)

    public init(target: WatchTerminalTarget) { self.target = target }
    /// The last phone exchange may still be draining when SwiftUI starts a
    /// one-shot direct read. Keep only the most recent waiting view task.
    public func refreshWhenIdle(using send: WatchInboxModel.Send) async {
        if isLoading {
            await withCheckedContinuation { waiter in
                waitingRead?.resume()
                waitingRead = waiter
            }
        }
        await refresh(using: send)
    }

    public func refresh(using send: WatchInboxModel.Send) async {
        guard !isLoading, !Task.isCancelled else { return }
        let generation = self.generation
        isLoading = true
        // WCSession cannot cancel an already sent exchange. Keep this guard
        // until its callback returns, even when stop invalidates the result.
        defer {
            isLoading = false
            waitingRead?.resume()
            waitingRead = nil
        }
        do {
            let response = try await send(.terminal(target))
            guard generation == self.generation, !Task.isCancelled else { return }
            switch response {
            case .terminal(let frame) where frame.targetID == target.id:
                let unchanged = self.frame?.text == frame.text
                unchangedReads = unchanged && error == nil ? unchangedReads + 1 : 0
                refreshDelay = unchangedReads >= 2 ? .seconds(6) : .seconds(3)
                if !unchanged { self.frame = frame }
                error = nil
                return
            case .failure(let message): error = message
            case .snapshot(let snapshot) where !snapshot.isEnabled:
                frame = nil
                error = "Enable Apple Watch in Graftty's Hosts screen on iPhone."
            default: error = "The terminal response didn't match this pane. Refresh the terminal list."
            }
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            self.error = "Couldn't reach your iPhone. Last terminal output is still shown."
        }
        unchangedReads = 0
        refreshDelay = .seconds(12)
    }
    public func stop() {
        generation += 1
        unchangedReads = 0
        refreshDelay = .seconds(3)
    }
}
