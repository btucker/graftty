import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

/// Connects (and wakes if needed) the target remote host before selecting a
/// worktree or pane.
///
/// `phase` is that selection's whole lifecycle; the connecting screen is
/// derived from it, so it cannot outlive the selection attempt it describes.
@MainActor
final class RemoteRouteSelector: ObservableObject {
    enum Target: Equatable {
        case worktree
        case pane(sessionName: String)
    }

    struct Request {
        let remoteMac: RemoteMac
        let worktreePath: String
        let target: Target
    }

    private enum Phase {
        case idle
        case resolving(Request, id: UUID, task: Task<Void, Never>)
        /// The target host could not be reached; the user may retry.
        case failed(Request, message: String)
    }

    @Published private var phase = Phase.idle

    /// The viewer owns its selector, so the two share a lifetime.
    private unowned let viewer: RemoteWorktreeViewerController
    private let presentError: @MainActor (String) -> Void

    init(viewer: RemoteWorktreeViewerController, presentError: @escaping @MainActor (String) -> Void) {
        self.viewer = viewer
        self.presentError = presentError
    }

    /// The screen shown in place of the terminal, if any.
    var wakeFlow: WakeFlow? {
        switch phase {
        case .idle:
            nil
        case .resolving(let request, _, _):
            request.target == .worktree
                ? WakeFlow(remoteMac: request.remoteMac, worktreePath: request.worktreePath, phase: .waking) : nil
        case .failed(let request, let message):
            WakeFlow(remoteMac: request.remoteMac, worktreePath: request.worktreePath, phase: .failed(message: message))
        }
    }

    /// Selects `request`, replacing any selection still connecting.
    func select(_ request: Request, source: WorktreePanes?, willApply: @escaping @MainActor () -> Void) {
        cancel()
        if request.target == .worktree,
           !viewer.canSelectRemoteWorktree(request.remoteMac, worktreePath: request.worktreePath) { return }
        guard let source else {
            if request.target == .worktree {
                willApply()
                viewer.selectRemoteWorktree(request.remoteMac, worktreePath: request.worktreePath, acknowledging: true)
            }
            return
        }
        let id = UUID()
        let ensure = viewer.ensureWorktree
        let task = Task { [weak self] in
            let result: Result<WorktreePanes, any Error>
            do {
                result = .success(try await ensure?(request.remoteMac, source) ?? source)
            } catch { result = .failure(error) }
            self?.finish(request, id: id, result: result, willApply: willApply)
        }
        phase = .resolving(request, id: id, task: task)
    }

    /// Abandons a selection still connecting and removes the connecting screen.
    func cancel() {
        switch phase {
        case .idle:
            return
        case .resolving(_, _, let task):
            task.cancel()
        case .failed:
            break
        }
        phase = .idle
    }

    /// Abandons a selection, connecting or failed, whose host is not in `savedHosts`.
    func cancelIfHostRemoved(savedHosts: [RemoteMac]) {
        let request: Request
        switch phase {
        case .idle: return
        case .resolving(let current, _, _), .failed(let current, _): request = current
        }
        if !savedHosts.contains(where: { RemoteMacIdentity($0) == RemoteMacIdentity(request.remoteMac) }) { cancel() }
    }

    /// Abandons a pane selection still connecting, for when the user focuses
    /// a terminal instead. A pane selection shows no connecting screen, so
    /// the terminals stay in reach. A worktree selection covers them, so a
    /// focus arriving during one is not the user's and does not end it.
    func cancelPaneSelection() {
        guard case .resolving(let request, _, _) = phase, request.target != .worktree else { return }
        cancel()
    }

    private func finish(
        _ request: Request, id: UUID,
        result: Result<WorktreePanes, any Error>, willApply: @MainActor () -> Void
    ) {
        guard case .resolving(_, id, _) = phase else { return }
        phase = .idle
        do {
            let worktree = try result.get()
            switch request.target {
            case .worktree:
                // The row may have started creating or deleting while connecting;
                // leave the current selection in place.
                guard viewer.canSelectRemoteWorktree(request.remoteMac, worktreePath: worktree.path) else { return }
                willApply()
                viewer.selectRemoteWorktree(request.remoteMac, worktreePath: worktree.path, acknowledging: true)
            case .pane(let sessionName):
                willApply()
                viewer.selectRemotePane(request.remoteMac, worktreePath: worktree.path, sessionName: sessionName, acknowledging: true)
            }
        } catch is CancellationError {
            // The caller cancelled; nothing to report.
        } catch {
            switch request.target {
            case .worktree: phase = .failed(request, message: error.localizedDescription)
            case .pane: presentError(error.localizedDescription)
            }
        }
    }
}
