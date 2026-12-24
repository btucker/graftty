#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Cold worktree detail omitted from hot `panes-state-v3` sidebar frames and
/// fetched on demand via `.worktreeDetail(worktreeID:knownRevision:)` when
/// viewing worktree context, timeline, agent milestones/results, or creation output.
public struct WorktreeDetail: Codable, Sendable, Equatable, Hashable {
    public struct AgentDetail: Codable, Sendable, Equatable, Hashable {
        public var id: String
        public var result: String?
        public var previousResults: [String]?
        public var milestones: [WorktreeBrief.Checkpoint]?
        public var launchSource: AgentLaunchSource?
        public var previousRoles: [AgentRole]?

        public init(
            id: String,
            result: String? = nil,
            previousResults: [String]? = nil,
            milestones: [WorktreeBrief.Checkpoint]? = nil,
            launchSource: AgentLaunchSource? = nil,
            previousRoles: [AgentRole]? = nil
        ) {
            self.id = id
            self.result = result
            self.previousResults = previousResults
            self.milestones = milestones
            self.launchSource = launchSource
            self.previousRoles = previousRoles
        }

        public var isEmpty: Bool {
            result == nil
                && (previousResults?.isEmpty ?? true)
                && (milestones?.isEmpty ?? true)
                && launchSource == nil
                && (previousRoles?.isEmpty ?? true)
        }
    }

    /// Deterministic content hash matching `SidebarWorktreeMetadata.detailRevision`.
    /// Empty string when no cold detail exists for this worktree.
    public var revision: String
    public var history: WorktreeHistory?
    public var briefHistory: [WorktreeBrief.Checkpoint]?
    public var briefPurposeChanges: [WorktreeBrief.PurposeChange]?
    public var creationProgressOutput: String?
    public var creationProgressOutputTruncated: Bool?
    public var agents: [AgentDetail]?

    public init(
        revision: String,
        history: WorktreeHistory? = nil,
        briefHistory: [WorktreeBrief.Checkpoint]? = nil,
        briefPurposeChanges: [WorktreeBrief.PurposeChange]? = nil,
        creationProgressOutput: String? = nil,
        creationProgressOutputTruncated: Bool? = nil,
        agents: [AgentDetail]? = nil
    ) {
        self.revision = revision
        self.history = history
        self.briefHistory = briefHistory
        self.briefPurposeChanges = briefPurposeChanges
        self.creationProgressOutput = creationProgressOutput
        self.creationProgressOutputTruncated = creationProgressOutputTruncated
        self.agents = agents
    }

    public var isEmpty: Bool {
        history?.hasVisibleContent != true
            && (briefHistory?.isEmpty ?? true)
            && (briefPurposeChanges?.isEmpty ?? true)
            && (creationProgressOutput?.isEmpty ?? true)
            && (agents?.isEmpty ?? true)
    }

    /// Computes a deterministic revision hash over all cold detail fields.
    public static func computeRevision(
        history: WorktreeHistory?,
        briefHistory: [WorktreeBrief.Checkpoint]?,
        briefPurposeChanges: [WorktreeBrief.PurposeChange]?,
        creationProgressOutput: String?,
        creationProgressOutputTruncated: Bool?,
        agents: [AgentDetail]?
    ) -> String {
        let probe = WorktreeDetail(
            revision: "",
            history: history,
            briefHistory: briefHistory,
            briefPurposeChanges: briefPurposeChanges,
            creationProgressOutput: creationProgressOutput,
            creationProgressOutputTruncated: creationProgressOutputTruncated,
            agents: agents
        )
        guard !probe.isEmpty else { return "" }
        let data = (try? JSONEncoder.canonical.encode(probe)) ?? Data()
        let digest = SHA256.hash(data: data)
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// Reply payload for `WorktreeManagementRequest.worktreeDetail`.
public enum WorktreeDetailResult: Sendable, Equatable {
    case detail(WorktreeDetail)
    case unchanged(revision: String)
    case empty
}

extension WorktreeDetailResult: Codable {
    private enum CodingKeys: String, CodingKey { case kind, detail, revision }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .detail(let detail):
            try c.encode("detail", forKey: .kind)
            try c.encode(detail, forKey: .detail)
        case .unchanged(let revision):
            try c.encode("unchanged", forKey: .kind)
            try c.encode(revision, forKey: .revision)
        case .empty:
            try c.encode("empty", forKey: .kind)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "detail":
            self = .detail(try c.decode(WorktreeDetail.self, forKey: .detail))
        case "unchanged":
            self = .unchanged(revision: try c.decode(String.self, forKey: .revision))
        case "empty":
            self = .empty
        case let kind:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: c,
                debugDescription: "unknown WorktreeDetailResult kind: \(kind)"
            )
        }
    }
}

extension WorktreePanes {
    /// Strips host-internal deduplication fields (`historyReceipts`,
    /// `consumedLaunchInputIDs`, `launchExpectations`, `launchTurns`, forge baselines, etc.)
    /// without removing user-visible history or cold detail.
    public func strippingHostInternalState() -> WorktreePanes {
        guard var metadata = sidebar else { return self }
        var changed = false
        if let brief = metadata.brief {
            let stripped = brief.strippingHostInternalState()
            if stripped != brief { metadata.brief = stripped; changed = true }
        }
        if let history = metadata.history {
            let stripped = history.strippingHostInternalState()
            let normalized: WorktreeHistory? = stripped.hasVisibleContent ? stripped : nil
            if normalized != history { metadata.history = normalized; changed = true }
        }
        return changed ? with(sidebar: metadata) : self
    }

    /// Extracts only the cold detail (stripped of host-internal state) tagged
    /// with a deterministic `revision`, without building a hot row projection.
    public func extractColdDetail() -> WorktreeDetail {
        let strippedHistory = sidebar?.history?.strippingHostInternalState()
        let cleanHistory: WorktreeHistory? = strippedHistory?.hasVisibleContent == true ? strippedHistory : nil
        let rawBriefHistory = sidebar?.brief?.history
        let briefHistory = (rawBriefHistory?.isEmpty == false) ? rawBriefHistory : nil
        let rawPurposeChanges = sidebar?.brief?.purposeChanges
        let briefPurposeChanges = (rawPurposeChanges?.isEmpty == false) ? rawPurposeChanges : nil
        let rawCreationOutput = creationProgress?.output
        let creationOutput = (rawCreationOutput?.isEmpty == false) ? rawCreationOutput : nil
        let creationOutputTruncated = (creationOutput != nil && creationProgress?.outputTruncated == true) ? true : nil

        let agentDetails: [WorktreeDetail.AgentDetail]? = agents.flatMap { list in
            let cold = list.compactMap { agent -> WorktreeDetail.AgentDetail? in
                let detail = WorktreeDetail.AgentDetail(
                    id: agent.id,
                    result: agent.result,
                    previousResults: (agent.previousResults?.isEmpty == false) ? agent.previousResults : nil,
                    milestones: (agent.milestones?.isEmpty == false) ? agent.milestones : nil,
                    launchSource: agent.launchSource,
                    previousRoles: (agent.previousRoles?.isEmpty == false) ? agent.previousRoles : nil
                )
                return detail.isEmpty ? nil : detail
            }
            return cold.isEmpty ? nil : cold
        }

        let revision = WorktreeDetail.computeRevision(
            history: cleanHistory,
            briefHistory: briefHistory,
            briefPurposeChanges: briefPurposeChanges,
            creationProgressOutput: creationOutput,
            creationProgressOutputTruncated: creationOutputTruncated,
            agents: agentDetails
        )

        return WorktreeDetail(
            revision: revision,
            history: cleanHistory,
            briefHistory: briefHistory,
            briefPurposeChanges: briefPurposeChanges,
            creationProgressOutput: creationOutput,
            creationProgressOutputTruncated: creationOutputTruncated,
            agents: agentDetails
        )
    }

    /// Splits this row into:
    /// 1. `hot`: sidebar-essential fields for `panes-state-v3`, stripping
    ///    host-internal state, `WorktreeHistory`, `WorktreeBrief.history`,
    ///    duplicated `lastAgentStop`, `creationProgress.output`, and cold
    ///    agent fields (`result`, `previousResults`, `milestones`,
    ///    `launchSource`, `previousRoles`).
    /// 2. `detail`: the omitted cold detail (also stripped of host-internal state)
    ///    tagged with a deterministic `detailRevision`.
    ///
    /// Idempotent when called on an already-hot relayed row: an existing
    /// `sidebar.detailRevision` is preserved if no local cold detail is inline.
    public func hotColdSplit() -> (hot: WorktreePanes, detail: WorktreeDetail) {
        let detail = extractColdDetail()
        let effectiveDetailRevision: String? = !detail.revision.isEmpty ? detail.revision : sidebar?.detailRevision

        var hotSidebar = sidebar
        if var s = hotSidebar {
            s.history = nil
            s.brief = s.brief?.hotWireProjection()
            if let last = s.lastAgentStop, last == s.unseenAgentStop {
                s.lastAgentStop = nil
            }
            s.detailRevision = effectiveDetailRevision
            hotSidebar = s
        } else if let effectiveDetailRevision {
            // Rare: creationProgress or agents had cold detail without SidebarWorktreeMetadata.
            let projectID = SidebarProjection.projectID(self)
            var created = SidebarWorktreeMetadata(id: "\(projectID):\(path)", projectID: projectID)
            created.detailRevision = effectiveDetailRevision
            hotSidebar = created
        }

        let hotCreationProgress: WorktreeCreationProgress? = creationProgress.map { progress in
            var copy = progress
            copy.output = ""
            return copy
        }

        let hotAgents: [AgentSessionInfo]? = agents?.map { agent in
            var copy = agent
            copy.result = nil
            copy.previousResults = nil
            copy.previousRoles = nil
            copy.milestones = nil
            copy.launchSource = nil
            return copy
        }

        let hot = with(
            sidebar: hotSidebar,
            creationProgress: hotCreationProgress,
            agents: hotAgents
        )
        return (hot, detail)
    }

    /// Hydrates a `WorktreePanes` row with on-demand `WorktreeDetail`,
    /// preserving all newer hot sidebar/layout/attention/status fields while
    /// replacing cold fields authoritatively so re-application is idempotent.
    public func applying(detail: WorktreeDetail) -> WorktreePanes {
        var nextSidebar = sidebar
        if var s = nextSidebar {
            s.history = detail.history?.hasVisibleContent == true ? detail.history : nil
            if let brief = s.brief {
                s.brief = brief.applyingColdDetail(
                    history: detail.briefHistory,
                    purposeChanges: detail.briefPurposeChanges
                )
            }
            nextSidebar = s
        }

        let nextCreationProgress: WorktreeCreationProgress? = creationProgress.map { progress in
            var copy = progress
            copy.output = detail.creationProgressOutput ?? ""
            if let truncated = detail.creationProgressOutputTruncated {
                copy.outputTruncated = truncated
            } else if copy.output.isEmpty {
                copy.outputTruncated = false
            }
            return copy
        }

        let nextAgents: [AgentSessionInfo]? = agents.map { list in
            let byID = Dictionary((detail.agents ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            return list.map { agent in
                var copy = agent
                let cold = byID[agent.id]
                copy.result = cold?.result
                copy.previousResults = cold?.previousResults
                copy.previousRoles = cold?.previousRoles
                copy.milestones = cold?.milestones
                copy.launchSource = cold?.launchSource
                return copy
            }
        }

        return with(
            sidebar: nextSidebar,
            creationProgress: nextCreationProgress,
            agents: nextAgents
        )
    }

    /// Evaluates a `worktreeDetail` RPC against this full worktree row.
    public func worktreeDetailResult(knownRevision: String?) -> WorktreeDetailResult {
        let detail = extractColdDetail()
        guard !detail.isEmpty else { return .empty }
        if let knownRevision, knownRevision == detail.revision {
            return .unchanged(revision: detail.revision)
        }
        return .detail(detail)
    }
}
