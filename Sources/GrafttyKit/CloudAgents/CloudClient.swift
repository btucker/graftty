#if os(macOS)
import Foundation
import GrafttyProtocol
import Security

public struct CloudResource: Identifiable, Sendable, Hashable {
    public let id: String
    public let name: String
    public var label: String { name + " · " + id.suffix(6) }
}

enum CloudKeychain {
    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.quotably.graftty.claude-platform",
         kSecAttrAccount as String: id.uuidString]
    }

    static func add(_ key: String, id: UUID) throws {
        var item = query(id)
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw ProviderError("Couldn’t save the Claude Platform key in Keychain.")
        }
    }

    static func read(_ id: UUID) throws -> String {
        var item = query(id)
        item[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, let key = String(data: data, encoding: .utf8) else {
            throw ProviderError("The saved Claude Platform key is unavailable. Unlock Keychain or add a new connection.")
        }
        return key
    }

    static func delete(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProviderError("Couldn’t remove the key from Keychain.")
        }
    }
}

private final class CloudTransport: NSObject, URLSessionTaskDelegate {
    static let session = URLSession(configuration: .ephemeral, delegate: CloudTransport(), delegateQueue: nil)

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The HTTP client and AWS profile cache are scoped to one immutable destination.
public struct CloudClient: Sendable {
    let config: CloudConnection
    private let unsavedKey: String?
    private let signer: CloudAWSSigner
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public init(_ config: CloudConnection, unsavedKey: String? = nil) {
        self.init(config, unsavedKey: unsavedKey) { try await CloudTransport.session.data(for: $0) }
    }

    init(_ config: CloudConnection, unsavedKey: String?, executor: any CLIExecutor = CLIRunner(),
         transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.config = config
        self.unsavedKey = unsavedKey
        self.signer = CloudAWSSigner(profile: config.profile, executor: executor)
        self.transport = transport
    }

    private func request(_ path: String, query: [String:String] = [:], body: [String:Any]? = nil) async throws -> URLRequest {
        let key = try config.auth == .profile ? "" : (unsavedKey ?? CloudKeychain.read(config.id))
        var request = try config.request(path, key: key, query: query)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if config.auth == .profile { request = try await signer.signed(request, region: config.region) }
        try Task.checkCancellation()
        return request
    }

    private func check(_ response: URLResponse, path: String) throws {
        guard let http = response as? HTTPURLResponse else { throw ProviderError("Invalid Claude response.") }
        switch http.statusCode {
        case 200...299: return
        case 403 where path == CloudConnection.workspacesPath:
            throw ProviderError("AWS denied workspace listing. Check aws-external-anthropic:ListWorkspaces access or enter the workspace ID manually.")
        case 401, 403: throw ProviderError("Access denied. Check credentials, workspace and permissions for \(path.components(separatedBy: "/")[0]).")
        case 429: throw ProviderError("Claude rate limit reached. Try again later.", isRateLimit: true)
        default: throw ProviderError("Claude returned HTTP \(http.statusCode). Check your workspace, agent, environment and resource choices.")
        }
    }

    private func data(_ path: String, query: [String:String] = [:], body: [String:Any]? = nil) async throws -> Data {
        let (data, response) = try await transport(request(path, query: query, body: body))
        try check(response, path: path)
        return data
    }

    private func object(_ path: String, query: [String:String] = [:], body: [String:Any]? = nil) async throws -> [String: Any] {
        let response = try await data(path, query: query, body: body)
        guard let value = try JSONSerialization.jsonObject(with: response) as? [String: Any] else {
            throw ProviderError("Unexpected Claude response.")
        }
        return value
    }

    /// Event history is newest first. Stop at the last folded event rather than
    /// repeatedly downloading the entire session. Replay pages in chronological order.
    private func list(_ path: String, query: [String:String] = [:], until: String? = nil,
                      maxPages: Int = .max) async throws -> [[String:Any]] {
        var params = query
        var cursors = Set<String>()
        var rows: [[String:Any]] = []
        var pages = 0
        repeat {
            let result = try await object(path, query: params)
            guard let page = result["data"] as? [[String:Any]] else { throw ProviderError("Claude returned an invalid list.") }
            for row in page {
                if let until, row["id"] as? String == until { return rows }
                rows.append(row)
            }
            pages += 1
            guard pages < maxPages else { break }
            // Organization lists use ID cursors, unlike Managed Agents pages.
            let workspaces = path == CloudConnection.workspacesPath
            if workspaces, result["has_more"] as? Bool != true { break }
            guard let next = result[workspaces ? "last_id" : "next_page"] as? String, !next.isEmpty else {
                if workspaces { throw ProviderError("Claude omitted the next workspace cursor.") }
                break
            }
            guard cursors.insert(next).inserted else { throw ProviderError("Claude repeated a page of results.") }
            params[workspaces ? "after_id" : "page"] = next
        } while true
        return rows
    }

    public func checkAWSProfile(executor: any CLIExecutor = CLIRunner()) async throws {
        let credentials = try await config.verifiedAWSCredentials(executor: executor)
        await signer.cache(credentials)
    }

    public func awsWorkspaces() async throws -> [CloudResource] {
        guard config.auth == .profile else { throw ProviderError("Select an AWS profile to list workspaces.") }
        let rows = try await list(CloudConnection.workspacesPath, query: ["include_default": "true"])
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let id = row["id"] as? String, id.hasPrefix("wrkspc_"), CloudConnection.validID(id),
                  row["archived_at"] as? String == nil, seen.insert(id).inserted else { return nil }
            return CloudResource(id: id, name: row["name"] as? String ?? id)
        }
    }

    public enum Resource: String, Sendable { case agents, environments, memoryStores = "memory_stores" }

    public func resources(_ resource: Resource) async throws -> [CloudResource] {
        try await list(resource.rawValue).compactMap {
            guard let id = $0["id"] as? String, CloudConnection.validID(id), $0["archived_at"] as? String == nil else { return nil }
            if resource == .environments, let settings = $0["config"] as? [String:Any], settings["type"] as? String != "cloud" { return nil }
            return CloudResource(id: id, name: $0["name"] as? String ?? id)
        }
    }

    public func createStore(_ name: String) async throws -> CloudResource {
        let result = try await object("memory_stores", body: ["name": name])
        guard let id = result["id"] as? String, CloudConnection.validID(id) else { throw ProviderError("Missing memory store ID.") }
        return CloudResource(id: id, name: name)
    }

    /// Rows from at most `maxPages` pages, in the provider's order.
    func rows(_ path: String, query: [String: String], maxPages: Int) async throws -> [[String: Any]] {
        try await list(path, query: query, maxPages: maxPages)
    }

    /// Nil when the session no longer exists.
    func session(_ id: String) async throws -> [String: Any]? {
        let path = "sessions/\(id)"
        let (data, response) = try await transport(request(path))
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        try check(response, path: path)
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError("Unexpected Claude response.")
        }
        return value
    }

    func launch(_ input: CloudLaunch) async throws -> String {
        guard !config.agent.isEmpty, !config.environment.isEmpty else { throw ProviderError("Select an agent and a cloud environment.") }
        let post = try await request("sessions", body: input.payload(for: config))
        // The POST includes the initial billable turn. A lost response does
        // not tell us whether Claude accepted it.
        let uncertain = ProviderError("The session may already be running. Check Claude Console before starting another session.")
        guard let (data, response) = try? await transport(post),
              let http = response as? HTTPURLResponse, http.statusCode < 500 else { throw uncertain }
        try check(response, path: "sessions")
        guard let result = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
              let id = result["id"] as? String, CloudConnection.validID(id) else { throw uncertain }
        return id
    }

    func events(_ session: String, after: String?) async throws -> [[String:Any]] {
        try await list("sessions/\(session)/events", query: ["order":"desc", "limit":"100"], until: after).reversed()
    }

    struct EventRejected: LocalizedError {
        let cause: Error
        var errorDescription: String? { cause.localizedDescription }
    }

    func send(_ event: [String:Any], to session: String) async throws {
        let path = "sessions/\(session)/events"
        let post: URLRequest
        do { post = try await request(path, body: ["events": [event]]) }
        catch { throw EventRejected(cause: error) }
        let (_, response) = try await transport(post)
        do { try check(response, path: path) }
        catch {
            if let http = response as? HTTPURLResponse, [401, 403, 429].contains(http.statusCode) {
                throw EventRejected(cause: error)
            }
            throw error
        }
    }

    public func interrupt(_ session: String) async throws {
        try await send(["type": "user.interrupt"], to: session)
    }

    public func files(session: String) async throws -> [CloudResource] {
        try await list("files", query: ["scope_id":session]).compactMap {
            guard let id = $0["id"] as? String, let name = $0["filename"] as? String,
                  CloudConnection.validID(id), $0["downloadable"] as? Bool != false else { return nil }
            return CloudResource(id: id, name: (name as NSString).lastPathComponent)
        }
    }

    func previewBytes(_ file: CloudResource) async throws -> Data {
        let path = "files/\(file.id)/content"
        let (bytes, response) = try await CloudTransport.session.bytes(for: request(path))
        try check(response, path: path)
        guard response.expectedContentLength <= RemoteOpenOffer.maxBytes else { throw FilePreviewLoader.Failure.tooLarge }
        var result = Data()
        for try await byte in bytes {
            guard result.count < RemoteOpenOffer.maxBytes else { throw FilePreviewLoader.Failure.tooLarge }
            result.append(byte)
        }
        return result
    }

    public func download(_ file: CloudResource, to destination: URL) async throws {
        let path = "files/\(file.id)/content"
        let (temporary, response) = try await CloudTransport.session.download(for: request(path))
        defer { try? FileManager.default.removeItem(at: temporary) }
        try check(response, path: path)
        try Data(contentsOf: temporary, options: .alwaysMapped).write(to: destination, options: .atomic)
    }
}
#endif
