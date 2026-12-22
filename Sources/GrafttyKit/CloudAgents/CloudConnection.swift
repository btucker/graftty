#if os(macOS)
import Foundation
import GrafttyProtocol

/// Connection metadata only. The Keychain item is indexed by the immutable connection ID.
public struct CloudConnection: Codable, Sendable, Identifiable, Equatable {
    public enum Auth: String, Codable, Sendable { case direct, awsKey, profile, codex }
    public let id: UUID
    public var name = ""
    public var auth: Auth = .profile {
        didSet {
            guard auth != oldValue else { return }
            allowPaired = false
            agent = ""
            environment = ""
        }
    }
    public var region = "us-west-2"
    public var workspace = ""
    public var profile = "default"
    public var agent = ""
    public var environment = ""
    public var allowPaired = false

    public init() { id = UUID() }
    public var isCodex: Bool { auth == .codex }
    public var isAWS: Bool { auth == .profile || auth == .awsKey }
    public var usesKeychain: Bool { auth == .direct || auth == .awsKey }
    public var platform: String { isCodex ? "Codex Cloud" : isAWS ? "Claude Platform on AWS" : "Claude API" }

    static let workspacesPath = "organizations/workspaces"

    func request(_ resource: String, key: String, query: [String: String] = [:]) throws -> URLRequest {
        guard !isCodex else { throw ProviderError("Codex Cloud uses the Codex CLI.") }
        let aws = isAWS
        let listingWorkspaces = auth == .profile && resource == Self.workspacesPath
        if aws {
            try AWSProviderPreferences(profile: auth == .profile ? profile : nil, regions: [region]).validate()
            guard region.range(of: #"^[a-z][a-z0-9-]*-[0-9]+\z"#, options: .regularExpression) != nil,
                  listingWorkspaces || (workspace.hasPrefix("wrkspc_") && Self.validID(workspace)) else {
                throw ProviderError("Enter a region and the AWS workspace ID beginning with wrkspc_.")
            }
        }
        guard resource.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ Self.validID(String($0)) }) else {
            throw ProviderError("Invalid Claude resource ID.")
        }
        var url = URLComponents()
        url.scheme = "https"
        url.host = aws ? "aws-external-anthropic.\(region).api.aws" : "api.anthropic.com"
        url.path = "/v1/" + resource
        var params = query
        if !listingWorkspaces { params["beta"] = "true" }
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        url.percentEncodedQuery = params.isEmpty ? nil : params.keys.sorted().map {
            $0 + "=" + (params[$0]?.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
        }.joined(separator: "&")
        guard let endpoint = url.url else { throw ProviderError("Invalid Claude endpoint.") }
        var request = URLRequest(url: endpoint, timeoutInterval: 45)
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if listingWorkspaces { return request }
        request.setValue("managed-agents-2026-04-01", forHTTPHeaderField: "anthropic-beta")
        if aws { request.setValue(workspace, forHTTPHeaderField: "anthropic-workspace-id") }
        if auth != .profile {
            guard !key.isEmpty, !key.contains(where: \.isWhitespace) else { throw ProviderError("Enter an API key.") }
            request.setValue(aws ? "Bearer " + key : key, forHTTPHeaderField: aws ? "Authorization" : "x-api-key")
        }
        return request
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count < 256 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}

public struct CloudRoute: Identifiable {
    public enum Step { case connect, defaults, launch }
    public let id = UUID()
    public var connection: CloudConnection?
    public var path: String?
    public var step: Step
    public init(connection: CloudConnection?, path: String?) {
        self.connection = connection
        self.path = path
        step = connection == nil ? .connect : path == nil ? .defaults : .launch
    }
}

public struct CloudSession: Identifiable, Codable, Sendable, Equatable {
    public let connectionID: UUID
    public let sessionID: String
    public let path: String
    public let name: String
    public var memory: [String]?
    public var previewSSHProfile: String?
    public var teamInboxID: UUID?
    public var teamInboxCount: Int?
    public var teamAddress: String? { teamInboxID.map { "graftty-cloud:" + $0.uuidString.lowercased() } }
    public var id: String { CloudSessionInfo.prefix + connectionID.uuidString + "-" + sessionID }
    public var binding: AgentChatBinding {
        .init(agentID: id, assignmentID: connectionID.uuidString, conversationID: sessionID)
    }

    public func isShared(on config: CloudConnection, path: String) -> Bool {
        config.id == connectionID && config.allowPaired && self.path == path
    }
}

public struct CloudLaunch: Sendable {
    public enum Access: String, CaseIterable, Sendable { case off, read = "read_only", write = "read_write" }
    public let connectionID: UUID
    public var task: String
    public var excerpts: [String] = []
    public var stores: [String: Access] = [:]
    public var repository = ""
    public var branch = ""
    public var githubToken = ""

    public init(connectionID: UUID, task: String = "") {
        self.connectionID = connectionID
        self.task = task
    }

    public static func sharedRole(in set: InstructionSet, key: String?) -> String {
        InstructionChain.paths(forKey: key ?? "").compactMap { set.documents[$0]?.shared }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    public var sharesWithWritableStore: Bool { !excerpts.isEmpty && stores.values.contains(.write) }

    func memorySummary(stores available: [CloudResource]) -> [String] {
        var lines = [excerpts.isEmpty ? "No local excerpts" : "Local excerpts included"]
        for id in stores.keys.sorted() {
            guard let access = stores[id], access != .off else { continue }
            let name = available.first { $0.id == id }?.name ?? id
            lines.append(String(name.prefix(100)) + (access == .write ? " · Read & write" : " · Read only"))
        }
        if lines.count == 1 { lines.append("No managed stores") }
        return lines
    }

    var prompt: String {
        ([task] + excerpts.map { "Selected project context:\n" + $0 }).joined(separator: "\n\n")
    }

    public static func githubURL(_ remote: String) -> String? {
        let prefixes = ["https://github.com/", "git@github.com:", "ssh://git@github.com/"]
        guard let prefix = prefixes.first(where: { remote.hasPrefix($0) }) else { return nil }
        var path = String(remote.dropFirst(prefix.count))
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))
            }
        }) else { return nil }
        return "https://github.com/" + path
    }

    func payload(for config: CloudConnection) throws -> [String: Any] {
        guard config.id == connectionID else { throw ProviderError("Review memory for the selected workspace.") }
        guard !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError("Enter a task.") }
        var resources: [[String: Any]] = []
        for id in stores.keys.sorted() {
            guard let access = stores[id], access != .off else { continue }
            guard resources.count < 8, CloudConnection.validID(id) else { throw ProviderError("Choose up to eight valid memory stores.") }
            resources.append(["type": "memory_store", "memory_store_id": id, "access": access.rawValue])
        }
        if !repository.isEmpty {
            guard let url = Self.githubURL(repository), !branch.isEmpty else {
                throw ProviderError("Enter a GitHub repository and a pushed branch, or turn off checkout.")
            }
            var git: [String: Any] = ["type": "github_repository", "url": url, "checkout": ["type": "branch", "name": branch]]
            if !githubToken.isEmpty { git["authorization_token"] = githubToken }
            resources.append(git)
        }
        return ["agent": config.agent, "environment_id": config.environment, "resources": resources,
                "initial_events": [Self.message(prompt)]]
    }

    static func message(_ text: String) -> [String: Any] {
        ["type": "user.message", "content": [["type":"text", "text":text + "\n\n" + CloudPreview.instructions(codex: false)]]]
    }
}
#endif
