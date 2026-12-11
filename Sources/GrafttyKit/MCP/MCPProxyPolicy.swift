import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Parent-local definitions. Never encode this policy into worker configuration.
public struct MCPProxyPolicy: Codable, Sendable {
    public enum Server: Codable, Sendable, Equatable {
        case stdio(executable: String, arguments: [String], environmentKeys: [String])
        case http(url: URL, bearerTokenEnvironment: String?)
    }
    public struct Authorization: Equatable, Sendable {
        public let server: Server
        // MCP identifiers compare byte-for-byte, including across a policy reload.
        let allowedTools: Set<Data>?

        public init(server: Server, allowedTools: [String]? = nil) {
            self.server = server
            self.allowedTools = allowedTools.map { Set($0.map { Data($0.utf8) }) }
        }
    }

    public struct Grant: Codable, Sendable {
        public var scope: MCPProxyScope
        public var host: RemoteMacConnectionSummary.ID
        public var expiresAt: Date
        public var revoked: Bool
        /// Restricts tools/list and tools/call. An omitted list permits all tools and an
        /// empty list permits none. Other MCP methods retain their normal behavior.
        public var allowedTools: [String]?
        public init(scope: MCPProxyScope, host: RemoteMacConnectionSummary.ID, expiresAt: Date, revoked: Bool = false, allowedTools: [String]? = nil) {
            self.allowedTools = allowedTools
            self.scope = scope; self.host = host; self.expiresAt = expiresAt; self.revoked = revoked
        }
    }
    public var servers: [String: Server]
    public var grants: [Grant]
    public init(servers: [String: Server], grants: [Grant]) { self.servers = servers; self.grants = grants }

    private enum PolicyFileError: LocalizedError, CustomStringConvertible {
        case unsafeDirectory
        case unsafeFile

        var description: String {
            switch self {
            case .unsafeDirectory:
                "The MCP policy must be in a real directory owned by you with group and other write access disabled."
            case .unsafeFile:
                "The MCP policy must be a regular file you own with mode 0600, a single hard link, and a size at most 1 MiB."
            }
        }

        var errorDescription: String? { description }
    }

    public static func load(from file: URL) throws -> Self {
        guard file.isFileURL else { throw PolicyFileError.unsafeFile }
        let parent: Int32
        do {
            parent = try LocalIPC.openOwnedDirectory(file.deletingLastPathComponent().path, disallowedMode: 0o022)
        } catch let error as POSIXError where [.EACCES, .EINVAL, .ELOOP, .ENOTDIR].contains(error.code) {
            throw PolicyFileError.unsafeDirectory
        }
        defer { close(parent) }
        let data: Data
        do {
            data = try LocalIPC.readRegularFile(
                directoryFD: parent, name: file.lastPathComponent, limit: 1 << 20, privateMode: true
            )
        } catch let error as POSIXError where [.EACCES, .EFBIG, .EINVAL, .ELOOP, .ENOTDIR].contains(error.code) {
            throw PolicyFileError.unsafeFile
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    public func authorize(_ scope: MCPProxyScope, peer: RemoteMacConnectionSummary.ID, now: Date = Date()) throws -> Server {
        let grant = try authorizeGrant(scope, peer: peer, now: now)
        // Legacy callers cannot enforce tool restrictions.
        guard grant.allowedTools == nil else { throw MCPProxyError.unauthorized }
        return grant.server
    }

    public func authorizeGrant(_ scope: MCPProxyScope, peer: RemoteMacConnectionSummary.ID, now: Date = Date()) throws -> Authorization {
        guard grants.count <= 4096, servers.count <= 256,
              Set(grants.map(\.scope.grantID)).count == grants.count,
              let grant = grants.first(where: { $0.scope.grantID == scope.grantID }), !grant.revoked,
              grant.expiresAt > now, grant.expiresAt.timeIntervalSince1970.isFinite,
              grant.host.fingerprint == peer.fingerprint,
              grant.host.deviceID.value.utf8.elementsEqual(peer.deviceID.value.utf8),
              grant.scope.generation == scope.generation, scope.generation > 0,
              grant.scope.repositoryID == scope.repositoryID,
              grant.scope.worktreePath.utf8.elementsEqual(scope.worktreePath.utf8),
              grant.scope.serverID.utf8.elementsEqual(scope.serverID.utf8),
              let entry = servers.first(where: { $0.key.utf8.elementsEqual(scope.serverID.utf8) }) else {
            throw MCPProxyError.unauthorized
        }
        return Authorization(server: entry.value, allowedTools: grant.allowedTools)
    }
}
