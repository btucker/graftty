import Foundation
import GrafttyProtocol

/// One immutable snapshot and its wire representation, shared by subscribers
/// to the same projection. Authentication and channel lifetimes stay separate.
public final class PanesStatePublication: Sendable {
    public let message: PanesStateMessage
    public let encoded: Data?

    public init(_ message: PanesStateMessage) {
        let wireMessage: PanesStateMessage
        if case let .snapshot(worktrees, sidebar, revision) = message, revision == nil {
            wireMessage = .snapshot(worktrees.map { $0.strippingHostInternalState() }, sidebar: sidebar, revision: nil)
        } else {
            wireMessage = message
        }
        self.message = wireMessage
        encoded = try? JSONEncoder.shared.encode(wireMessage)
    }

    public static func snapshot(_ worktrees: [WorktreePanes], sidebar: SidebarSnapshot? = nil) -> PanesStatePublication {
        .init(.snapshot(worktrees, sidebar: sidebar))
    }
}
