#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// @spec AGENT-6.2
/// Canonical Graftty identity for one top-level provider session. The suffix
/// derives from the provider's opaque session identity. A transport that must
/// register before that identity exists supplies a launch-scoped nonce, which
/// the derived identity replaces. Mutable provider display names never route.
public struct TeamAgentIdentity: RawRepresentable, Hashable, Codable, Sendable {
    public let runtime: TeamHookRuntime
    public let suffix: String

    public var rawValue: String { "\(runtime.rawValue)-\(suffix)" }

    public init(runtime: TeamHookRuntime, nativeSessionID: String) {
        self.runtime = runtime
        let digest = SHA256.hash(data: Data(nativeSessionID.utf8))
        self.suffix = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    public init?(rawValue: String) {
        guard let separator = rawValue.firstIndex(of: "-") else { return nil }
        let runtimeText = String(rawValue[..<separator])
        let suffixStart = rawValue.index(after: separator)
        let suffix = String(rawValue[suffixStart...])
        guard let runtime = TeamHookRuntime(rawValue: runtimeText),
              suffix.count == 12,
              suffix.allSatisfy({ character in
                  ("0"..."9").contains(String(character))
                      || ("a"..."f").contains(String(character))
              }) else {
            return nil
        }
        self.runtime = runtime
        self.suffix = suffix
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard let identity = Self(rawValue: rawValue) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid team agent identity: \(rawValue)"
            )
        }
        self = identity
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct TeamAgentDescriptor: Equatable, Sendable {
    public let id: TeamAgentIdentity
    public let teamID: String
    public let worktreePath: String
    public let runtime: TeamHookRuntime
    public let identitySource: String
    public let displayName: String?
    public let paneSessionName: String?
    public let registeredAt: Date
    public let isReachable: Bool
    public let transport: TeamAgentTransport?
    let pid: Int32
    let processStartTimeMicroseconds: Int64?
    /// The address this agent had before its first turn.
    var launchAgentID: String?

    public func address(worktreeAddress: String) -> String {
        "\(worktreeAddress)#\(id.rawValue)"
    }
}

public enum TeamAgentDirectoryError: Error, Equatable, CustomStringConvertible {
    case explicitAgentNotFound(String)
    case explicitAgentUnavailable(String)

    public var description: String {
        switch self {
        case .explicitAgentNotFound(let id):
            return "team agent not found: \(id)"
        case .explicitAgentUnavailable(let id):
            return "team agent is no longer reachable: \(id)"
        }
    }
}

/// @spec AGENT-6.3
/// Snapshot resolver for top-level agents. A caller supplies reachability so
/// app code can combine process, pane, and native-transport checks without
/// putting UI state into this value type.
public struct TeamAgentDirectory: Sendable {
    public let agents: [TeamAgentDescriptor]

    public init(
        records: [TeamPresenceRecord],
        isReachable: (TeamPresenceRecord) -> Bool
    ) {
        self.agents = records.compactMap { record in
            guard record.isSubagent != true else { return nil }
            let source = Self.identitySource(for: record)
            return TeamAgentDescriptor(
                id: Self.identity(for: record),
                teamID: record.teamID,
                worktreePath: record.worktree,
                runtime: record.runtime,
                identitySource: source,
                displayName: record.nativeDisplayName,
                paneSessionName: record.paneSessionName,
                registeredAt: record.registeredAt,
                isReachable: isReachable(record),
                transport: record.transport,
                pid: record.pid,
                processStartTimeMicroseconds: record.processStartTimeMicroseconds,
                launchAgentID: record.launchAgentID
            )
        }.sorted(by: Self.isOrderedBefore)
    }

    /// The single canonical-identity derivation for a presence record; every
    /// consumer (directory, ownership resolver, delivery services) must agree
    /// on it or agent-pinned rows become unroutable.
    public static func identity(for record: TeamPresenceRecord) -> TeamAgentIdentity {
        record.agentID.flatMap(TeamAgentIdentity.init(rawValue:))
            ?? TeamAgentIdentity(
                runtime: record.runtime,
                nativeSessionID: identitySource(for: record)
            )
    }

    /// Whether `record`'s process started as the launch that `agentID` names.
    /// The first turn replaces a Codex launch ID, and new messages to it are
    /// refused from then on, but a row may already be addressed to it.
    static func isLaunch(_ agentID: String, of record: TeamPresenceRecord) -> Bool {
        record.launchAgentID == agentID && record.isSubagent != true
    }

    /// Readdresses rows sent to a launch to the agent it became.
    static func followingLaunches(
        _ messages: [TeamInboxMessage],
        records: [TeamPresenceRecord]
    ) -> [TeamInboxMessage] {
        messages.map { message in
            guard let target = message.to.agentID,
                  let record = records.first(where: { isLaunch(target, of: $0) }) else { return message }
            var readdressed = message
            readdressed.to = TeamInboxEndpoint(
                member: message.to.member,
                worktree: message.to.worktree,
                runtime: message.to.runtime,
                agentID: identity(for: record).rawValue
            )
            return readdressed
        }
    }

    static func identitySource(for record: TeamPresenceRecord) -> String {
        record.runtimeSessionID
            ?? record.agentID
            ?? [
                record.paneSessionName ?? "no-pane",
                String(record.pid),
                record.processStartTimeMicroseconds.map(String.init) ?? "no-start",
            ].joined(separator: ":")
    }

    /// Resolves nil to the earliest reachable agent across runtimes. An
    /// explicit ID never falls through to another agent or a worktree queue.
    public func resolve(
        worktreePath: String,
        explicitAgentID: String?
    ) throws -> TeamAgentDescriptor? {
        try resolve(
            worktreePath: worktreePath,
            runtime: nil,
            explicitAgentID: explicitAgentID
        )
    }

    /// A runtime-qualified address defaults only within that provider. Exact
    /// IDs remain global and fail closed; they are never silently replaced by
    /// another agent of the requested runtime.
    public func resolve(
        worktreePath: String,
        runtime: TeamHookRuntime?,
        explicitAgentID: String?
    ) throws -> TeamAgentDescriptor? {
        let worktreeCandidates = agents.filter { $0.worktreePath == worktreePath }
        guard let explicitAgentID else {
            let candidates = worktreeCandidates.filter { candidate in
                runtime == nil || candidate.runtime == runtime
            }
            return candidates.first(where: \.isReachable)
        }
        let exactCandidates = worktreeCandidates.filter { candidate in
            candidate.id.rawValue == explicitAgentID
                && (runtime == nil || candidate.runtime == runtime)
        }
        guard !exactCandidates.isEmpty else {
            throw TeamAgentDirectoryError.explicitAgentNotFound(explicitAgentID)
        }
        guard let exact = exactCandidates.first(where: \.isReachable) else {
            throw TeamAgentDirectoryError.explicitAgentUnavailable(explicitAgentID)
        }
        return exact
    }

    /// The exact agent a sender addressed. If it is gone, throws an error that
    /// lists the worktree's other reachable agents so the sender can choose.
    /// `displayedWorktree` is empty for a paired Mac, which must not mistake a
    /// path on this Mac for one of its own.
    func recipient(
        _ agentID: String,
        in worktreePath: String,
        excluding senderAgentID: String?,
        displayedWorktree: String
    ) throws -> TeamAgentDescriptor? {
        func others() -> [String] {
            agents.filter {
                $0.worktreePath == worktreePath && $0.isReachable
                    && $0.id.rawValue != agentID && $0.id.rawValue != senderAgentID
            }.map { $0.address(worktreeAddress: displayedWorktree) }
        }
        func localSender() -> TeamHookRuntime? {
            agents.first { $0.worktreePath == worktreePath && $0.id.rawValue == senderAgentID }?.runtime
        }
        do {
            return try resolve(worktreePath: worktreePath, explicitAgentID: agentID)
        } catch TeamAgentDirectoryError.explicitAgentNotFound(let id) {
            if let renamed = agents.first(where: {
                $0.worktreePath == worktreePath && $0.launchAgentID == id && $0.isReachable
                    && $0.id.rawValue != senderAgentID
            }) {
                throw TeamInboxRequestError.agentAddressChanged(
                    id, to: renamed.address(worktreeAddress: displayedWorktree)
                )
            }
            throw TeamInboxRequestError.agentNotFound(id, others: others(), localSender: localSender())
        } catch TeamAgentDirectoryError.explicitAgentUnavailable(let id) {
            throw TeamInboxRequestError.agentUnavailable(id, others: others(), localSender: localSender())
        }
    }

    static func isOrderedBefore(
        _ lhs: TeamAgentDescriptor,
        _ rhs: TeamAgentDescriptor
    ) -> Bool {
        if lhs.registeredAt != rhs.registeredAt {
            return lhs.registeredAt < rhs.registeredAt
        }
        return lhs.id.rawValue < rhs.id.rawValue
    }
}

/// Resolves the canonical identity belonging to one provider hook invocation.
/// A native session ID is authoritative when present; pane fallback exists
/// only for older hook payloads that do not carry a session identity.
public enum TeamAgentSessionIdentityResolver {
    public static func agentID(
        records: [TeamPresenceRecord],
        teamID: String,
        worktree: String,
        runtime: TeamHookRuntime,
        sessionID: String?,
        paneSessionName: String?
    ) -> String? {
        let candidates = records.filter { record in
            record.teamID == teamID
                && record.worktree == worktree
                && record.runtime == runtime
        }
        if let sessionID {
            return candidates.first(where: { $0.runtimeSessionID == sessionID })?.agentID
        }
        guard let paneSessionName else { return nil }
        let identities = Set(candidates.compactMap { record in
            record.paneSessionName == paneSessionName ? record.agentID : nil
        })
        guard identities.count == 1 else { return nil }
        return identities.first
    }
}

public enum TeamAgentReachability {
    /// Whether the registered process still runs, even if it cannot take
    /// messages right now.
    static func isRunning(_ record: TeamPresenceRecord) -> Bool {
        guard record.pid > 0,
              TeamPresenceMonitor.kernelIsAlive(record.pid) else {
            return false
        }
        guard let expectedStart = record.processStartTimeMicroseconds else { return true }
        return ProcessIdentityReader.startTimeMicroseconds(ofPID: record.pid) == expectedStart
    }

    public static func isReachable(_ record: TeamPresenceRecord) -> Bool {
        guard isRunning(record) else { return false }
        guard let transport = record.transport else { return true }
        let socketPath: String
        switch transport {
        case .claude(let path, _):
            socketPath = path
        case .codex(_, let path, _, _):
            socketPath = path
        case .antigravity:
            // A loopback port has no file to check; a refused send leaves
            // the rows unread for retry.
            return true
        }
        return ClaudePeerSessionRegistry.isSocket(atPath: socketPath)
    }

    /// The one reachability view shared by every native-delivery decision —
    /// Codex app-server delivery, Claude peer delivery, and the hook-side
    /// default-agent computation. If those views diverge, an untargeted
    /// head-of-queue row can be claimed by both services (double-send) or by
    /// neither (wedged worktree queue).
    ///
    /// Per-record rules:
    /// - The record's process must be alive per `liveness`; a recorded start
    ///   time must match the live one, while a nil recorded start is
    ///   tolerated as unverifiable-but-alive (mirroring `cleanupStale`,
    ///   which preserves nil-start records).
    /// - `.claude` transport: the peer socket must exist. Claude delivery is
    ///   socket-addressed and pane-blind, so no pane gate applies.
    /// - `.codex` transport: the app-server socket must exist, and a
    ///   recorded pane session must be live.
    /// - `.antigravity` transport: gated like a record with no transport,
    ///   because hook delivery through the pane remains its fallback.
    /// - No transport: a recorded live pane session is required — the record
    ///   has no native endpoint of its own, so hook delivery through its
    ///   pane is the only route.
    public static func isReachableForNativeDelivery(
        _ record: TeamPresenceRecord,
        liveness: some TeamDeliveryLivenessChecking,
        isSocket: (String) -> Bool = ClaudePeerSessionRegistry.isSocket(atPath:)
    ) -> Bool {
        guard record.pid > 0,
              let currentStart = liveness.processStartTimeMicroseconds(ofPID: record.pid) else {
            return false
        }
        if let expectedStart = record.processStartTimeMicroseconds,
           currentStart != expectedStart {
            return false
        }
        switch record.transport {
        case .claude(let socketPath, _):
            return isSocket(socketPath)
        case .codex(_, let socketPath, _, _):
            guard isSocket(socketPath) else { return false }
            guard let pane = record.paneSessionName else { return true }
            return liveness.isLivePaneSession(pane)
        case .antigravity, nil:
            guard let pane = record.paneSessionName else { return false }
            return liveness.isLivePaneSession(pane)
        }
    }
}

/// Resolves the author of a CLI-authored team message. Wrapper-launched
/// sessions provide an explicit identity; plugin-only sessions recover the
/// same identity from the live presence bound to their terminal pane. An
/// ambiguous lookup returns nil so callers use the worktree-default address
/// instead of attributing a message to the wrong agent.
public enum TeamCallerAgentIdentityResolver {
    public static func resolve(
        explicitAgentID: String?,
        worktree: String,
        paneSessionName: String?,
        records: [TeamPresenceRecord],
        isReachable: (TeamPresenceRecord) -> Bool
    ) -> String? {
        let owned = records.filter { record in
            record.worktree == worktree
                && record.paneSessionName == paneSessionName
                && record.isSubagent != true
                && isReachable(record)
        }
        let identities = Set(owned.map(TeamAgentDirectory.identity(for:)))
        // Pane environments can inherit another agent's ID. Treat it as a
        // hint only after checking ownership in this worktree and pane.
        if let explicit = explicitAgentID.flatMap(TeamAgentIdentity.init(rawValue:)),
           identities.contains(explicit) {
            return explicit.rawValue
        }
        if let explicitAgentID,
           let launched = owned.first(where: { $0.launchAgentID == explicitAgentID }) {
            return TeamAgentDirectory.identity(for: launched).rawValue
        }
        guard identities.count == 1 else { return nil }
        return identities.first?.rawValue
    }
}
