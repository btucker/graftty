import Foundation
import GrafttyProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct NativeConversationStore: Sendable {
    let codex: URL
    let claude: URL
    let replicas: URL
    private let mountedWorkspace: String?
    private var localWorkspace: Bool { mountedWorkspace == nil }

    init(codex: URL = CodexHomeMirror.defaultSourceDirectory(),
         claude: URL = ClaudePeerSessionRegistry.defaultDirectory().deletingLastPathComponent(),
         replicas: URL = AppState.defaultDirectory.appendingPathComponent("conversation-replicas"), mountedWorkspace: String? = nil) {
        self.codex = codex; self.claude = claude; self.replicas = replicas
        self.mountedWorkspace = mountedWorkspace
    }

    static let limit = 128 * 1024 * 1024
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func inventory(_ tree: WorktreeEntry) -> [NativeConversation] {
        var rows: [NativeConversation] = []
        var positions: [String: Int] = [:]
        func add(_ row: NativeConversation) {
            let key = row.id.lowercased()
            if let index = positions[key] {
                if row.primary { rows[index] = row }
            } else {
                positions[key] = rows.count
                rows.append(row)
            }
        }
        for agent in tree.agents where agent.launchTargetWorktree == nil || agent.launchTargetWorktree == tree.path {
            func record(_ session: String?, assignment: UUID, primary: Bool = false) {
                let issue: String?
                if agent.provider == .antigravity { issue = "Antigravity native history migration is unsupported." }
                else if session.flatMap(UUID.init(uuidString:)) == nil { issue = "No native session ID was retained for this assignment." }
                else { issue = nil }
                add(.init(provider: agent.provider, sessionID: session, assignmentID: assignment, name: agent.name,
                          primary: primary, issue: issue))
            }
            record(agent.providerSessionID ?? agent.resumingSessionID, assignment: agent.assignmentID, primary: tree.isRecordedPrimaryAgent(agent))
            for (assignment, sessions) in agent.retainedProviderSessions ?? [:] {
                for session in sessions.sorted() { record(session, assignment: assignment) }
            }
            let earlier = Set(agent.results.map(\.assignmentID)).union(agent.transcriptHistory?.map(\.key) ?? [])
            for assignment in earlier.sorted(by: { $0.uuidString < $1.uuidString })
                where agent.retainedProviderSessions?[assignment] == nil && assignment != agent.assignmentID {
                record(nil, assignment: assignment)
            }
        }
        for response in tree.history?.responses ?? [] {
            let runtime = response.runtime.trimmingCharacters(in: .whitespacesAndNewlines)
            let provider = TeamHookRuntime(rawValue: runtime.lowercased())
            let label = provider?.displayName ?? (runtime.isEmpty ? "Unknown provider" : runtime)
            let session = response.sessionID.flatMap { $0.isEmpty ? nil : $0 }
            let issue: String?
            if provider == nil || provider == .antigravity { issue = label + " native history migration is unsupported." }
            else if session.flatMap(UUID.init(uuidString:)) == nil { issue = "This recorded response has no usable native session ID." }
            else { issue = nil }
            let name = session == nil ? "Response " + response.id : label
            add(.init(provider: provider ?? .antigravity, sessionID: session, assignmentID: nil, name: name, issue: issue,
                      recordedProvider: provider == nil ? label : nil, historyRecordID: session == nil ? response.id : nil))
        }
        return rows
    }

    private final class Scope {
        let path: String
        let excluded: [String]
        let local: Bool
        let hostRoot: String?
        private var relatives: [String: String] = [:]

        init(_ path: String, excluding paths: [String] = [], local: Bool = false, mountedWorkspace: String? = nil) {
            self.local = local
            let root = Self.clean(path, local: local)
            self.path = root
            self.hostRoot = mountedWorkspace.map(CanonicalPath.canonicalize) ?? (local ? root : nil)
            self.excluded = paths.map { Self.clean($0, local: local) }.filter { $0 != root && Self.contains(root, $0) }
        }

        private static func clean(_ path: String, local: Bool) -> String {
            guard path.hasPrefix("/"), !path.contains("\0") else { return "" }
            // A source path received on another host must never be resolved using this host's symlinks.
            let absolute = local ? CanonicalPath.canonicalize(path) : path
            var components: [Substring] = []
            for component in absolute.split(separator: "/") {
                if component == ".." { if !components.isEmpty { components.removeLast() } }
                else if component != "." { components.append(component) }
            }
            return "/" + components.joined(separator: "/")
        }

        private static func contains(_ root: String, _ path: String) -> Bool {
            !root.isEmpty && !path.isEmpty && (path == root || path.hasPrefix(root == "/" ? "/" : root + "/"))
        }

        func relative(_ cwd: String) -> String? {
            if let known = relatives[cwd] { return known }
            let candidate = Self.clean(cwd, local: local)
            guard Self.contains(path, candidate), !excluded.contains(where: { Self.contains($0, candidate) }) else { return nil }
            let suffix = candidate.dropFirst(path.count).split(separator: "/")
            guard !suffix.contains(".git") else { return nil }
            if let hostRoot {
                var directory = URL(fileURLWithPath: hostRoot)
                for component in suffix {
                    directory.appendPathComponent(String(component))
                    guard Self.contains(hostRoot, CanonicalPath.canonicalize(directory.path)) else { return nil }
                    if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) { return nil }
                }
            }
            let relative = suffix.joined(separator: "/")
            if relatives.count < 1024 { relatives[cwd] = relative }
            return relative
        }

        func rebased(_ cwd: String, onto destination: String?) throws -> String? {
            guard let suffix = relative(cwd) else { throw LinuxHostSetupError.invalidPlan("The native working directory is outside the selected worktree.") }
            guard let destination else { return nil }
            return suffix.isEmpty ? destination : URL(fileURLWithPath: destination).appendingPathComponent(suffix).path
        }
    }

    private func project(_ path: String) -> URL {
        let slug = path.utf16.map { unit -> UInt8 in
            switch unit { case 48...57, 65...90, 97...122: UInt8(unit); default: 45 }
        }
        return claude.appendingPathComponent("projects").appendingPathComponent(String(decoding: slug, as: UTF8.self))
    }

    private func logs(_ runtime: TeamHookRuntime, path: String, onError: (any Error) throws -> Void) throws -> [URL] {
        let root = runtime == .codex ? codex : claude
        func files(_ directory: URL) throws -> [URL] {
            do { return try NativeHistoryFile.entries(in: directory, under: root) }
            catch { try onError(error); return [] }
        }
        if runtime == .claude {
            let projects = claude.appendingPathComponent("projects")
            let exact = Set([project(path).lastPathComponent, project(Scope(path, local: localWorkspace).path).lastPathComponent])
            let directories = try files(projects).filter { directory in
                exact.contains { slug in
                    directory.lastPathComponent == slug || directory.lastPathComponent.hasPrefix(slug + "-")
                        || (slug.count >= 180 && directory.lastPathComponent.hasPrefix(String(slug.prefix(180))))
                }
            }
            return try directories.flatMap { dir in
                try files(dir).filter { $0.pathExtension == "jsonl" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            }
        }
        func dated(_ url: URL, digits: Int) throws -> [URL] {
            try files(url).filter { $0.lastPathComponent.utf8.count == digits && $0.lastPathComponent.utf8.allSatisfy { (48...57).contains($0) } }
        }
        var rollouts = try files(codex.appendingPathComponent("archived_sessions"))
        for year in try dated(codex.appendingPathComponent("sessions"), digits: 4) {
            for month in try dated(year, digits: 2) {
                for day in try dated(month, digits: 2) { rollouts += try files(day) }
            }
        }
        return rollouts.filter { $0.lastPathComponent.hasPrefix("rollout-") && $0.pathExtension == "jsonl" && id(of: $0) != nil }
    }

    private func id(of url: URL) -> UUID? {
        UUID(uuidString: String(url.deletingPathExtension().lastPathComponent.suffix(36)))
    }

    private static func date(_ string: String?) -> Date? {
        guard let string else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = format.date(from: string) { return date }
        format.formatOptions = [.withInternetDateTime]
        return format.date(from: string)
    }

    private func ownsHeader(_ url: URL, runtime: TeamHookRuntime, scope: Scope, since: Date?) throws -> Bool {
        let (file, _) = try NativeHistoryFile.openLog(url, under: runtime == .codex ? codex : claude)
        defer { try? file.close() }
        var data = Data()
        var examined = 0
        while examined < 8 * 1024 * 1024, let bytes = try file.read(upToCount: 16 * 1024), !bytes.isEmpty {
            data.append(bytes)
            examined += bytes.count
            while let end = data.firstIndex(of: 10) {
                guard let row = try JSONSerialization.jsonObject(with: data[..<end]) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
                let header: [String: Any]
                let session: String?
                if runtime == .codex {
                    guard row["type"] as? String == "session_meta", let meta = row["payload"] as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
                    header = meta
                    session = meta["id"] as? String
                } else {
                    guard row["cwd"] != nil else { data.removeSubrange(...end); continue }
                    header = row
                    session = row["sessionId"] as? String
                }
                guard let cwd = header["cwd"] as? String, session.flatMap(UUID.init(uuidString:)) == id(of: url) else { throw CocoaError(.fileReadCorruptFile) }
                guard scope.relative(cwd) != nil else { return false }
                if let since {
                    guard let date = Self.date(header["timestamp"] as? String ?? row["timestamp"] as? String) else { throw CocoaError(.fileReadCorruptFile) }
                    return date >= since
                }
                return true
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    func discover(_ tree: WorktreeEntry, nativePath: String? = nil, excluding: [String] = [],
                  unboundSince: Date? = nil, allowUnbound: Bool = true) throws -> [NativeConversation] {
        var rows = Self.inventory(tree)
        guard allowUnbound else { return rows }
        let path = nativePath ?? tree.path
        let scope = Scope(path, excluding: excluding, local: localWorkspace, mountedWorkspace: mountedWorkspace)
        let cutoff = [tree.createdAt, unboundSince].compactMap { $0 }.max()
        for runtime in [TeamHookRuntime.codex, .claude] {
            var incomplete = false
            var known = Set(rows.filter { $0.provider == runtime }.compactMap { $0.sessionID?.lowercased() })
            for log in try logs(runtime, path: path, onError: { _ in incomplete = true }) {
                guard let id = id(of: log)?.uuidString.lowercased(), !known.contains(id) else { continue }
                do {
                    if try ownsHeader(log, runtime: runtime, scope: scope, since: cutoff) {
                        rows.append(.init(provider: runtime, sessionID: id, assignmentID: nil, name: runtime.displayName))
                        known.insert(id)
                    }
                } catch { incomplete = true }
            }
            if incomplete {
                rows.append(.init(provider: runtime, sessionID: nil, assignmentID: nil, name: runtime.displayName + " history discovery",
                                  issue: "Some " + runtime.displayName + " history could not be inspected. Retry the inventory."))
            }
        }
        return rows
    }

    private struct SubagentLog {
        let id: String
        let log: Data
        let metadata: Data?

        var filename: String { "agent-" + id + ".jsonl" }
        static func valid(_ id: String) -> Bool {
            (1...80).contains(id.utf8.count) && id.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }

    private struct History {
        let main: Data
        let subagents: [SubagentLog]

        // Fixed-width lengths bound every allocation before decoding native bytes.
        // Sorting at capture time keeps the digest stable when files are unchanged.
        func encoded() -> Data {
            var result = Data()
            func count(_ value: Int) {
                withUnsafeBytes(of: UInt32(value).bigEndian) { result.append(contentsOf: $0) }
            }
            func append(_ bytes: Data) { count(bytes.count); result.append(bytes) }
            append(main)
            count(subagents.count)
            for agent in subagents {
                append(Data(agent.id.utf8))
                append(agent.log)
                append(agent.metadata ?? Data())
            }
            return result
        }

        static func decode(_ data: Data) throws -> History {
            let invalid = CocoaError(.fileReadCorruptFile)
            var cursor = data.startIndex
            func take(_ count: Int) throws -> Data {
                guard count >= 0, count <= data.endIndex - cursor else { throw invalid }
                defer { cursor += count }
                return data[cursor..<(cursor + count)]
            }
            func count() throws -> Int { try take(4).reduce(0) { ($0 << 8) | Int($1) } }
            func read(upTo limit: Int) throws -> Data {
                let size = try count()
                guard size <= limit else { throw invalid }
                return try take(size)
            }
            let main = try read(upTo: NativeConversationStore.limit)
            let total = try count()
            guard (1...256).contains(total) else { throw invalid }
            var agents = [SubagentLog]()
            var ids = Set<String>()
            for _ in 0..<total {
                let id = String(decoding: try read(upTo: 80), as: UTF8.self)
                guard SubagentLog.valid(id), ids.insert(id).inserted else { throw invalid }
                let log = try read(upTo: NativeConversationStore.limit)
                let metadata = try read(upTo: 64 * 1024)
                guard !log.isEmpty else { throw invalid }
                agents.append(.init(id: id, log: log, metadata: metadata.isEmpty ? nil : metadata))
            }
            guard !main.isEmpty, cursor == data.endIndex else { throw invalid }
            return History(main: main, subagents: agents)
        }
    }

    private static func validSubagentMetadata(_ data: Data) throws -> Bool {
        guard let meta = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              meta["agentType"] is String else { return false }
        let portableKeys = Set(["agentType", "description", "name", "agentName", "agentId", "model", "color", "prompt"])
        return meta.allSatisfy { portableKeys.contains($0.key) && $0.value is String }
    }

    private func session(_ row: NativeConversation) throws -> UUID {
        guard row.recordedProvider == nil, row.issue == nil, row.provider != .antigravity, let raw = row.sessionID, let id = UUID(uuidString: raw) else {
            throw LinuxHostSetupError.invalidPlan(row.issue ?? "Unsupported provider or session ID.")
        }
        return id
    }

    private static func referencesPersistedOutput(_ row: [String: Any]) -> Bool {
        guard row["type"] as? String == "user", let message = row["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { return false }
        func reference(_ text: String) -> Bool { text.contains("<persisted-output>") && text.contains("/tool-results/") }
        return blocks.contains { block in
            guard block["type"] as? String == "tool_result" else { return false }
            if let content = block["content"] as? String { return reference(content) }
            return (block["content"] as? [[String: Any]])?.contains { ($0["text"] as? String).map(reference) == true } == true
        }
    }

    /// Rewrite provider-owned cwd fields. Prompts and tool arguments retain their original contents.
    private func validated(_ data: Data, conversation: NativeConversation, scope: Scope, destination: String?,
                           subagent: String? = nil, externalToolOutput: (() -> Void)? = nil) throws -> Data {
        let id = try session(conversation)
        let invalid = LinuxHostSetupError.invalidPlan("The native log is incomplete or does not belong to this session and worktree.")
        guard data.last == 10, !scope.path.isEmpty else { throw invalid }
        var owned = false
        var ownedSubagent = false
        var result = Data()
        var changedLog = false
        for (index, line) in data.split(separator: 10).enumerated() {
            guard var row = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw invalid }
            var changed = false
            if conversation.provider == .codex {
                let type = row["type"] as? String
                guard index != 0 || type == "session_meta" else { throw invalid }
                if type == "session_meta" || type == "turn_context" {
                    guard var meta = row["payload"] as? [String: Any] else { throw invalid }
                    if type == "session_meta" {
                        guard index == 0, (meta["id"] as? String).flatMap(UUID.init(uuidString:)) == id, meta["cwd"] is String else { throw invalid }
                        owned = true
                    }
                    if let cwd = meta["cwd"] as? String, let new = try scope.rebased(cwd, onto: destination), new != cwd {
                        meta["cwd"] = new
                        row["payload"] = meta
                        changed = true
                    }
                }
            } else {
                if let externalToolOutput, Self.referencesPersistedOutput(row) { externalToolOutput() }
                if row["sessionId"] != nil, (row["sessionId"] as? String).flatMap(UUID.init(uuidString:)) != id { throw invalid }
                if let subagent {
                    if let agent = row["agentId"] as? String, agent != subagent { throw invalid }
                    if row["isSidechain"] as? Bool == true, row["agentId"] as? String == subagent { ownedSubagent = true }
                }
                if let cwd = row["cwd"] as? String {
                    guard (row["sessionId"] as? String).flatMap(UUID.init(uuidString:)) == id else { throw invalid }
                    if let new = try scope.rebased(cwd, onto: destination), new != cwd { row["cwd"] = new; changed = true }
                    owned = true
                }
            }
            if changed || changedLog {
                if !changedLog { result.append(data[..<line.startIndex]); changedLog = true }
                if changed { result.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])) }
                else { result.append(line) }
                result.append(10)
                guard result.count <= Self.limit else { throw LinuxHostSetupError.invalidPlan("The restored native history exceeds 128 MiB.") }
            }
        }
        guard owned, subagent == nil || ownedSubagent else { throw invalid }
        return changedLog ? result : data
    }

    func snapshot(_ conversation: NativeConversation, path: String, destinationID: UUID? = nil,
                  resumeIssue: String?, excluding: [String] = []) throws -> (ConversationSnapshot, Data) {
        let uuid = try session(conversation)
        let scope = Scope(path, excluding: excluding, local: localWorkspace, mountedWorkspace: mountedWorkspace)
        var inventoryError: (any Error)?
        let found = try logs(conversation.provider, path: path, onError: { inventoryError = $0 }).filter { id(of: $0) == uuid }
        if found.isEmpty, let inventoryError { throw inventoryError }
        let log: URL
        if found.count == 1, let only = found.first { log = only }
        else if conversation.provider == .claude, let canonical = found.first(where: { $0.deletingLastPathComponent().path == project(scope.path).path }) {
            log = canonical
        } else { throw LinuxHostSetupError.invalidPlan("The native history is missing or has duplicate session IDs.") }
        let (history, auxiliaryIssue) = try capture(log, conversation: conversation, scope: scope, path: path)
        try verifyPredecessors(found.filter { $0 != log }, conversation: conversation, scope: scope, path: path, current: history)
        let data = history.subagents.isEmpty ? history.main : history.encoded()
        guard data.count <= Self.limit else { throw LinuxHostSetupError.invalidPlan("The native conversation exceeds 128 MiB.") }
        return (.init(conversation: conversation, sourcePath: path, size: data.count, sha256: Self.digest(data), destinationID: destinationID,
                      resumeIssue: resumeIssue ?? auxiliaryIssue, version: history.subagents.isEmpty ? 1 : 2), data)
    }

    /// A verified return from a different directory can leave the original Claude project
    /// log in place. Only the root project log may advance those earlier copies.
    private func verifyPredecessors(_ files: [URL], conversation: NativeConversation, scope: Scope, path: String, current: History) throws {
        for file in files {
            let (earlier, issue) = try capture(file, conversation: conversation, scope: scope, path: path)
            guard issue == nil, try contains(earlier, in: current) else {
                throw LinuxHostSetupError.invalidPlan("A second native history with this session ID diverged. Both copies were preserved.")
            }
        }
    }

    private func capture(_ log: URL, conversation: NativeConversation, scope: Scope, path: String) throws -> (History, String?) {
        let root = conversation.provider == .codex ? codex : claude
        var signatures: [URL: TeamFileSignature] = [:]
        func capture(_ file: URL, limit: Int = Self.limit) throws -> Data {
            let (data, signature) = try NativeHistoryFile.capture(file, under: root, limit: limit)
            signatures[file] = signature
            return data
        }
        var issue: String?
        func referencedOutput() { issue = issue ?? "This Claude session refers to a separate persisted tool result. Its history was copied." }
        let main = try validated(capture(log), conversation: conversation, scope: scope, destination: path, externalToolOutput: referencedOutput)
        var subagents: [SubagentLog] = []
        if conversation.provider == .claude {
            let directory = log.deletingPathExtension()
            let entries = try NativeHistoryFile.entries(in: directory, under: root)
            var remainingBytes = Self.limit - main.count
            for entry in entries {
                guard entry.lastPathComponent == "subagents" else {
                    issue = issue ?? "Claude has auxiliary session files that this version cannot restore."
                    continue
                }
                let files = try NativeHistoryFile.entries(in: entry, under: root)
                let names = Set(files.map(\.lastPathComponent))
                for file in files {
                    if file.lastPathComponent.hasSuffix(".meta.json"),
                       names.contains(String(file.lastPathComponent.dropLast(10)) + ".jsonl") { continue }
                    let name = file.deletingPathExtension().lastPathComponent
                    let id = String(name.dropFirst(6))
                    guard name.hasPrefix("agent-"), file.pathExtension == "jsonl", SubagentLog.valid(id) else {
                        issue = issue ?? "Claude has auxiliary session files that this version cannot restore."
                        continue
                    }
                    guard subagents.count < 256, remainingBytes > 0 else { throw LinuxHostSetupError.invalidPlan("The Claude session exceeds the migration limit.") }
                    let bytes = try capture(file, limit: remainingBytes)
                    let data = try validated(bytes, conversation: conversation, scope: scope, destination: path, subagent: id, externalToolOutput: referencedOutput)
                    remainingBytes -= data.count
                    var metadata: Data?
                    let sidecar = file.deletingPathExtension().appendingPathExtension("meta.json")
                    if names.contains(sidecar.lastPathComponent) {
                        let bytes = try capture(sidecar, limit: min(remainingBytes, 64 * 1024))
                        if try Self.validSubagentMetadata(bytes) {
                            metadata = bytes
                            remainingBytes -= bytes.count
                        } else {
                            issue = issue ?? "Claude subagent metadata uses fields that this version cannot restore."
                        }
                    }
                    subagents.append(.init(id: id, log: data, metadata: metadata))
                }
                guard try NativeHistoryFile.entries(in: entry, under: root) == files else { throw CocoaError(.fileReadCorruptFile) }
            }
            guard try NativeHistoryFile.entries(in: directory, under: root) == entries else { throw CocoaError(.fileReadCorruptFile) }
        }
        for (file, signature) in signatures {
            guard try NativeHistoryFile.signature(file, under: root) == signature else {
                throw LinuxHostSetupError.invalidPlan("The native conversation changed during capture. Retry the copy.")
            }
        }
        return (History(main: main, subagents: subagents), issue)
    }

    private func replica(_ snapshot: ConversationSnapshot, at path: String) throws -> URL {
        let id = try session(snapshot.conversation)
        guard snapshot.version == 1 || (snapshot.version == 2 && snapshot.conversation.provider == .claude),
              snapshot.size > 0, snapshot.size <= Self.limit, snapshot.sha256.utf8.count == 64,
              snapshot.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw LinuxHostSetupError.invalidPlan("Unsupported or invalid conversation snapshot.")
        }
        return replicas.appendingPathComponent(Self.digest(Data(path.utf8))).appendingPathComponent(snapshot.conversation.provider.rawValue)
            .appendingPathComponent(id.uuidString).appendingPathComponent(snapshot.sha256 + ".jsonl")
    }

    func archive(_ snapshot: ConversationSnapshot, at path: String) throws -> Data {
        let data = try NativeHistoryFile.read(replica(snapshot, at: path), under: replicas, limit: snapshot.size)
        guard data.count == snapshot.size, Self.digest(data) == snapshot.sha256 else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    /// Loads an already-stored replica matching `(path, conversation, prefixSHA256)`
    /// whose length equals `offset` and SHA-256 equals `prefixSHA256`, enabling
    /// append-only suffix transfers without re-sending the verified prefix.
    func archiveByPrefix(conversation: NativeConversation, at path: String, offset: Int, prefixSHA256: String) throws -> Data? {
        guard offset > 0, offset <= Self.limit, prefixSHA256.utf8.count == 64,
              prefixSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        let id = try session(conversation)
        let url = replicas.appendingPathComponent(Self.digest(Data(path.utf8)))
            .appendingPathComponent(conversation.provider.rawValue)
            .appendingPathComponent(id.uuidString)
            .appendingPathComponent(prefixSHA256 + ".jsonl")
        guard let data = try? NativeHistoryFile.read(url, under: replicas, limit: offset),
              data.count == offset, Self.digest(data) == prefixSHA256 else {
            return nil
        }
        return data
    }

    func hasCopy(_ snapshot: ConversationSnapshot, at path: String) -> Bool {
        (try? archive(snapshot, at: path)) != nil
    }

    func discardCopy(_ snapshot: ConversationSnapshot, at path: String) throws {
        try NativeHistoryFile.remove(replica(snapshot, at: path), under: replicas)
    }

    private func history(_ data: Data, snapshot: ConversationSnapshot) throws -> History {
        if snapshot.version == 1 { return History(main: data, subagents: []) }
        return try History.decode(data)
    }

    func supersedes(_ prior: ConversationSnapshot, with next: ConversationSnapshot, at path: String) -> Bool {
        guard prior.conversation.provider == next.conversation.provider,
              prior.conversation.sessionID?.lowercased() == next.conversation.sessionID?.lowercased(),
              prior.sourcePath == next.sourcePath, prior.sourceWorktreeID == next.sourceWorktreeID,
              prior.resumeIssue != nil || next.resumeIssue == nil else { return false }
        if prior.sha256 == next.sha256 { return prior.version == next.version && prior.size == next.size }
        guard let old = try? history(archive(prior, at: path), snapshot: prior),
              let new = try? history(archive(next, at: path), snapshot: next) else { return false }
        return (try? contains(old, in: new)) == true
    }

    private func contains(_ old: History, in new: History) throws -> Bool {
        guard try suffix(after: old.main, in: new.main) != nil else { return false }
        let byID = Dictionary(uniqueKeysWithValues: new.subagents.map { ($0.id, $0) })
        for previous in old.subagents {
            guard let candidate = byID[previous.id], try suffix(after: previous.log, in: candidate.log) != nil,
                  previous.metadata == nil || candidate.metadata == previous.metadata else { return false }
        }
        return true
    }

    private func validatedHistory(_ data: Data, snapshot: ConversationSnapshot, destination: String?) throws -> History {
        let source = try history(data, snapshot: snapshot)
        let scope = Scope(snapshot.sourcePath)
        var external = false
        let main = try validated(source.main, conversation: snapshot.conversation, scope: scope, destination: destination, externalToolOutput: { external = true })
        let agents = try source.subagents.map {
            if let metadata = $0.metadata, try !Self.validSubagentMetadata(metadata) { throw CocoaError(.fileReadCorruptFile) }
            return SubagentLog(id: $0.id, log: try validated($0.log, conversation: snapshot.conversation, scope: scope,
                                                             destination: destination, subagent: $0.id, externalToolOutput: { external = true }), metadata: $0.metadata)
        }
        if external, destination != nil {
            throw LinuxHostSetupError.invalidPlan("This Claude session refers to a separate persisted tool result. Its history was copied.")
        }
        return History(main: main, subagents: agents)
    }

    func receive(_ data: Data, snapshot: ConversationSnapshot, at path: String) throws {
        let target = try replica(snapshot, at: path)
        guard data.count == snapshot.size, Self.digest(data) == snapshot.sha256 else {
            throw LinuxHostSetupError.invalidPlan("The conversation transfer is incomplete. Retry the copy.")
        }
        _ = try validatedHistory(data, snapshot: snapshot, destination: nil)
        try NativeHistoryFile.publish(data, at: target, under: replicas, repairReplica: true)
    }

    private func rollout(_ log: Data, session: UUID) throws -> URL {
        guard let end = log.firstIndex(of: 10) else { throw CocoaError(.fileReadCorruptFile) }
        let meta = try JSONSerialization.jsonObject(with: log[..<end]) as? [String: Any]
        let payload = meta?["payload"] as? [String: Any]
        let date = Self.date(payload?["timestamp"] as? String ?? meta?["timestamp"] as? String)
        // Older synthetic or legacy headers may omit their timestamp. Keep their filename stable on retry.
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy/MM/dd'/rollout-'yyyy-MM-dd'T'HH-mm-ss"
        let stem = format.string(from: date ?? Date(timeIntervalSince1970: 0))
        return codex.appendingPathComponent("sessions/" + stem + "-" + session.uuidString.lowercased() + ".jsonl")
    }

    /// Compare newline-delimited records independently. A provider can change JSON key order
    /// on a round trip. Only the verified suffix is taken from the incoming history.
    func suffix(after prefix: Data, in candidate: Data) throws -> Data? {
        if candidate.starts(with: prefix) { return candidate.dropFirst(prefix.count) }
        var left = prefix.startIndex
        var right = candidate.startIndex
        while left < prefix.endIndex {
            guard let leftEnd = prefix[left...].firstIndex(of: 10), let rightEnd = candidate[right...].firstIndex(of: 10) else { return nil }
            let lhs = prefix[left..<leftEnd], rhs = candidate[right..<rightEnd]
            if lhs != rhs {
                func canonical(_ line: Data) throws -> Data {
                    try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: line), options: [.sortedKeys, .withoutEscapingSlashes])
                }
                guard try canonical(lhs) == canonical(rhs) else { return nil }
            }
            left = leftEnd + 1
            right = rightEnd + 1
        }
        return candidate[right...]
    }

    func install(_ snapshot: ConversationSnapshot, at path: String, nativePath: String? = nil,
                 returning: Bool = false, previouslyAccepted: Bool = false) throws {
        let destination = Scope(nativePath ?? path, local: localWorkspace).path
        let logs = try validatedHistory(archive(snapshot, at: path), snapshot: snapshot, destination: destination)
        let uuid = try session(snapshot.conversation)
        let root = snapshot.conversation.provider == .codex ? codex : claude
        var writes: [(file: URL, bytes: Data, replacing: TeamFileSignature?)] = []
        let conflict = LinuxHostSetupError.invalidPlan("The destination already has a different history. Both copies were preserved.")

        func prepare(_ file: URL, _ bytes: Data, subagent: String? = nil, metadata: Bool = false) throws {
            guard try NativeHistoryFile.exists(file, under: root) else {
                writes.append((file, bytes, nil))
                return
            }
            let (existing, signature) = try NativeHistoryFile.capture(file, under: root, limit: Self.limit)
            if existing == bytes { return }
            guard !metadata, returning || previouslyAccepted else { throw conflict }
            let verified = try validated(existing, conversation: snapshot.conversation, scope: Scope(destination), destination: destination, subagent: subagent)
            if let remainder = try suffix(after: verified, in: bytes) {
                if remainder.isEmpty { return }
                guard returning, existing.count <= Self.limit - remainder.count else { throw conflict }
                writes.append((file, existing + remainder, signature))
            } else if previouslyAccepted, try suffix(after: bytes, in: verified) != nil {
                return
            } else { throw conflict }
        }

        if snapshot.conversation.provider == .codex {
            let found = try self.logs(.codex, path: destination, onError: { throw $0 }).filter { id(of: $0) == uuid }
            guard found.count <= 1 else { throw LinuxHostSetupError.invalidPlan("Multiple destination rollouts have this session ID.") }
            let target = try found.first ?? rollout(logs.main, session: uuid)
            try prepare(target, logs.main)
        } else {
            guard project(destination).lastPathComponent.utf8.count <= 200 else {
                throw LinuxHostSetupError.invalidPlan("The destination path requires a shortened Claude project directory. Choose a shorter path and retry.")
            }
            let file = project(destination).appendingPathComponent(uuid.uuidString.lowercased() + ".jsonl")
            let predecessors = try self.logs(.claude, path: nativePath ?? path, onError: { throw $0 }).filter { id(of: $0) == uuid && $0.path != file.path }
            if !predecessors.isEmpty {
                guard returning || previouslyAccepted else { throw conflict }
                try verifyPredecessors(predecessors, conversation: snapshot.conversation, scope: Scope(destination, local: localWorkspace),
                                       path: destination, current: logs)
            }
            let directory = file.deletingPathExtension().appendingPathComponent("subagents")
            for agent in logs.subagents {
                let target = directory.appendingPathComponent(agent.filename)
                try prepare(target, agent.log, subagent: agent.id)
                if let metadata = agent.metadata {
                    try prepare(target.deletingPathExtension().appendingPathExtension("meta.json"), metadata, metadata: true)
                }
            }
            // Preflight every conflict before publishing files. Expose the primary log last.
            try prepare(file, logs.main)
        }
        for write in writes {
            try NativeHistoryFile.publish(write.bytes, at: write.file, under: root, replacing: write.replacing)
        }
    }
}
