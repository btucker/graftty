#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

/// Decisions the worktree list makes, kept apart from its view so tests
/// can call them directly.
extension WorktreeListContent {
    static func applyProjectSelection(_ project: SidebarProject, navigation: SidebarNavigationState,
                                      session: MobileWorktreeListSession, keepsCreations: Bool) {
        // Invalidate before changing modes: offline and compact project picks
        // do not call beginSelectingWorktree, but must still cancel old opens.
        session.supersedeOpens(keepingCreations: keepsCreations)
        navigation.showProject(project.id)
    }

    static func requiresManagementOpen(
        _ worktree: WorktreePanes,
        includesRemoteWorktrees: Bool,
        providerAvailable: Bool
    ) -> Bool {
        worktree.state == .closed
            && includesRemoteWorktrees
            && providerAvailable
    }

    static func shouldApplySelectionIntent(
        capturedGeneration: UInt64,
        currentGeneration: UInt64
    ) -> Bool {
        capturedGeneration == currentGeneration
    }

    /// What a non-`.deleted` delete response asks the UI to do.
    enum DeleteFailure: Equatable {
        /// Present the Force Delete confirmation (IOS-9.8).
        case confirmForce(stderr: String, shortStatus: String)
        /// Present a non-retryable error toast.
        case toast(String)
    }

    /// IOS-9.8: a force-allowed error asks for confirmation; any other
    /// response is a flat, non-retryable toast.
    static func deleteFailure(for response: WorktreeManagementResponse) -> DeleteFailure {
        if case let .error(_, message, forceAllowed, shortStatus) = response {
            return forceAllowed
                ? .confirmForce(stderr: message, shortStatus: shortStatus ?? "")
                : .toast(message)
        }
        return .toast("The remote host returned an unexpected response.")
    }
}
#endif
