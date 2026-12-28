import Foundation
import GrafttyProtocol
import SwiftUI

/// What the page for a worktree whose folder is gone can do. `dismiss` and
/// `recreate` return a message to show when they fail.
@MainActor
public struct DeletedWorktreeActions {
    public let branch: String
    /// Whether the branch still exists and no other worktree has it checked out.
    public let canRecreate: () async -> Bool
    public let dismiss: () async -> String?
    public private(set) var recreate: () async -> String?
    /// Whether recreating would close terminals or remove conversations.
    public let removesContent: Bool

    public init(branch: String, removesContent: Bool, canRecreate: @escaping () async -> Bool,
                dismiss: @escaping () async -> String?, recreate: @escaping () async -> String?) {
        self.branch = branch
        self.removesContent = removesContent
        self.canRecreate = canRecreate
        self.dismiss = dismiss
        self.recreate = recreate
    }

    /// Recreating removes the row first, which can take the page and its error away with it.
    public func reportingRecreationFailure(to report: @escaping (String) -> Void) -> Self {
        var reporting = self
        reporting.recreate = {
            let message = await recreate()
            if let message { report(message) }
            return message
        }
        return reporting
    }

    /// Recreating removes the row first, so the branch is checked again: it may
    /// have been deleted or checked out since the page appeared.
    func recreateIfAvailable() async -> String? {
        guard await canRecreate() else {
            return "Graftty couldn't confirm that the branch \(branch) still exists and isn't checked out in another worktree."
        }
        return await recreate()
    }

    /// Uses requests that every host version already answers.
    public static func remote(
        _ row: WorktreePanes,
        send: @escaping (WorktreeManagementRequest) async throws -> WorktreeManagementResponse
    ) -> DeletedWorktreeActions {
        func attempt(_ request: WorktreeManagementRequest, succeeded: (WorktreeManagementResponse) -> Bool) async -> String? {
            do {
                let response = try await send(request)
                if succeeded(response) { return nil }
                if case .error(_, let message, _, _) = response { return message }
                return "The host returned an unexpected response."
            } catch { return error.localizedDescription }
        }
        func delete() async -> String? {
            // Hosts refuse to delete a pinned worktree (REMOTE-13.70).
            if row.sidebar?.isPinned == true, let repositoryID = row.repositoryID,
               let message = await attempt(.setWorktreePinned(repositoryID: repositoryID, worktreeID: row.path, isPinned: false),
                                           succeeded: { $0 == .ok }) {
                return message
            }
            return await attempt(.delete(worktreeID: row.path, force: false)) {
                if case .deleted = $0 { true } else { false }
            }
        }
        return DeletedWorktreeActions(branch: row.displayBranch, removesContent: row.layout != nil || row.agents?.isEmpty == false, canRecreate: {
            guard row.repositoryID != nil, case .repositories(let repositories)? = try? await send(.listRepositories) else { return false }
            return repositories.first { $0.id == row.repositoryID }?.branches.contains {
                $0.name == row.displayBranch && $0.source == .local && $0.mountedWorktreeID == nil
            } == true
        }, dismiss: delete, recreate: {
            guard let repositoryID = row.repositoryID else { return "This worktree's project is unknown." }
            // The row still occupies the path, so it goes first.
            if let message = await delete() { return message }
            var agent = WorktreeAgentConfiguration()
            agent.launchAgent = false
            return await attempt(.create(repositoryID: repositoryID,
                                         worktreeName: recreatedName(path: row.path, branch: row.displayBranch),
                                         branchName: row.displayBranch, existingSource: .local,
                                         launchDefaultAgent: false, agent: agent)) {
                if case .created = $0 { true } else { false }
            }
        })
    }

    /// The name that puts the checkout back where it was. A worktree from
    /// outside `.worktrees`, or one with an opaque relayed path, is named after its branch.
    /// The row is gone by the time Graftty checks the name, so a name it would reject is changed.
    public nonisolated static func recreatedName(path: String, branch: String, occupied: Set<String> = []) -> String {
        var name = branch
        if path.hasPrefix("/"), let root = path.range(of: "/.worktrees/", options: .backwards) {
            name = String(path[root.upperBound...])
        }
        return WorktreeNameSanitizer.restoreName(name, occupied: occupied)
    }
}

public extension WorktreePanes {
    /// Its folder was deleted outside Graftty. A creation that failed before Git made
    /// the folder is stale too, and its page shows what went wrong instead.
    var isDeletedOnDisk: Bool { state == .stale && !isMainCheckout && !showsCreationProgress }

    /// Terminals or conversations outlive the folder, so they stay on screen.
    var keepsContentAfterDeletion: Bool { layout != nil || agents?.contains { $0.presentationSessionName != nil } == true }
}

/// Fills the page of a deleted worktree, or sits above what remains of it.
public struct DeletedWorktreeNotice: View {
    private enum Work { case dismissing, recreating }

    private let actions: DeletedWorktreeActions
    private let isBanner: Bool
    private let foreground: Color
    private let background: Color
    private let onDismissed: () -> Void
    @State private var canRecreate = false
    @State private var work: Work?
    @State private var failure: String?
    @State private var confirmsRecreation = false

    public init(actions: DeletedWorktreeActions, isBanner: Bool, foreground: Color = .primary, background: Color = .clear,
                onDismissed: @escaping () -> Void = {}) {
        self.actions = actions
        self.isBanner = isBanner
        self.foreground = foreground
        self.background = background
        self.onDismissed = onDismissed
    }

    public var body: some View {
        Group {
            if isBanner {
                VStack(alignment: .leading, spacing: 8) { content }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(foreground.opacity(0.06))
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "folder.badge.questionmark").font(.largeTitle).accessibilityHidden(true)
                    content.multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .worktreeHeaderWatermarkOverflow()
            }
        }
        .foregroundStyle(foreground)
        .background(background)
        .task { canRecreate = await actions.canRecreate() }
    }

    @ViewBuilder private var content: some View {
        Text("This folder was deleted").font(isBanner ? .headline : .title3.weight(.semibold))
        Text(canRecreate ? "The branch \(actions.branch) still exists. Recreating replaces this row. Its name, pin and conversations are removed, and its terminals close." : "Dismiss this worktree to remove it from the list.")
            .font(.callout).foregroundStyle(foreground.opacity(0.65))
        if let failure { Text(failure).font(.callout).textSelection(.enabled) }
        HStack(spacing: 12) {
            Button("Dismiss") { run(.dismissing) }
            if canRecreate {
                Button("Recreate from branch") {
                    if actions.removesContent { confirmsRecreation = true } else { run(.recreating) }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("deleted-worktree-recreate")
                .confirmationDialog("Recreate the worktree for \(actions.branch)?", isPresented: $confirmsRecreation, titleVisibility: .visible) {
                    Button("Recreate", role: .destructive) { run(.recreating) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Its conversations are removed and its open terminals close. This stops any agent or command still running in them.")
                }
            }
            if work != nil { ProgressView().controlSize(.small) }
        }
        .disabled(work != nil)
    }

    private func run(_ next: Work) {
        guard work == nil else { return }
        work = next
        failure = nil
        Task { @MainActor in
            failure = next == .dismissing ? await actions.dismiss() : await actions.recreateIfAvailable()
            work = nil
            if next == .dismissing, failure == nil { onDismissed() }
        }
    }
}
