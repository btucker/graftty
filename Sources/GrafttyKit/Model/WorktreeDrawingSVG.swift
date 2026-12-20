import Foundation
import GrafttyProtocol

/// Re-exported from `GrafttyProtocol` so callers importing only `GrafttyKit`
/// continue to resolve `WorktreeDrawingSVG` without an extra import.
public typealias WorktreeDrawingSVG = GrafttyProtocol.WorktreeDrawingSVG

/// A validated agent drawing. The revision changes with the drawing or its
/// hue, so clients refetch exactly when the rendered image changes.
public struct WorktreeDrawing: Codable, Sendable, Equatable {
    public var svg: String
    public var revision: String
    /// The agent's few words naming the drawing (AGENT-3.45); nil for older drawings.
    public var description: String?
    /// When the drawing was adopted; nil for older drawings.
    public var adoptedAt: Date?
    /// Saved drawings from before the varied composition guidance lack this flag.
    private var usesVariedCompositionGuidance: Bool?

    public init(svg: String, hue: Double, description: String? = nil, adoptedAt: Date? = nil) {
        self.svg = svg
        self.description = description
        self.adoptedAt = adoptedAt
        self.usesVariedCompositionGuidance = true
        self.revision = WorktreeDrawingSVG.revision(svg: svg, hue: hue)
    }

    /// Older drawings are square; current ones are drawn wide.
    public var canvas: WorktreeDrawingSVG.Canvas { WorktreeDrawingSVG.canvas(of: svg) ?? .square }

    public enum Redraw: Sendable {
        case widen, varyComposition, first, firstWithName
    }

    /// @spec AGENT-3.51
    /// While a linked worktree has no drawing, the application shall ask that worktree's agent at turn start to draw one on the wide canvas, leaving the home checkout without a request.
    /// The drawing request for a turn start: a first drawing for a linked
    /// worktree without one, otherwise any pending redraw.
    public static func turnStartRequest(forWorktreePath path: String, in repos: [RepoEntry]) -> Redraw? {
        guard let repo = repos.first(where: { $0.path != path && $0.worktrees.contains { $0.path == path } }),
              let worktree = repo.worktrees.first(where: { $0.path == path }) else { return nil }
        guard let drawing = worktree.drawing else {
            return worktree.awaitingAgentName == true && worktree.customName == nil ? .firstWithName : .first
        }
        return drawing.redraw
    }

    public var redraw: Redraw? {
        if canvas == .square { return .widen }
        return usesVariedCompositionGuidance == true ? nil : .varyComposition
    }

    /// @spec AGENT-3.46
    /// While a linked worktree needs a first drawing or a one-time redraw, the application shall
    /// list at turn start the descriptions of up to eight of the most recently adopted other drawings
    /// in its repository and ask for a different subject and composition.
    public static func descriptionsInUse(besidesWorktreePath path: String, in repos: [RepoEntry], limit: Int = 8) -> [String] {
        guard let repo = repos.first(where: { $0.path != path && $0.worktrees.contains { $0.path == path } }),
              let worktree = repo.worktrees.first(where: { $0.path == path }),
              worktree.drawing == nil || worktree.drawing?.redraw != nil else { return [] }
        return repo.worktrees.filter { $0.path != path }.compactMap(\.drawing)
            .filter { $0.description != nil }
            .sorted { ($0.adoptedAt ?? .distantPast) > ($1.adoptedAt ?? .distantPast) }
            .prefix(limit).compactMap(\.description)
    }
}
