import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import Testing

/// A script in Claude's place. It confirms requests, and otherwise says only what the test tells it to.
struct StandInClaude {
    typealias JSON = [String: Any]

    /// A child keeps its output open, as Claude's own background commands can.
    private static let script = #"""
    #!/bin/bash
    cd "$(dirname "$0")"
    n=1; while [ -e "heard.$n" ]; do n=$((n + 1)); done
    printf '%s\n' "$@" > "arguments.$n"
    env > "environment.$n"
    touch "heard.$n" "say.$n"
    echo $$ > "pid.new" && mv pid.new "pid.$n"
    if [ -e lingers ]; then trap '' TERM; fi
    if [ -e exits ]; then exit "$(cat exits)"; fi
    if [ -e leaves ]; then sleep 1000 & echo $! > child.new && mv child.new "child.$n"; exit 0; fi
    if [ -e fails ]; then echo "No such conversation" >&2; exit 1; fi
    tail -n +1 -f "say.$n" &
    echo $! > child.new && mv child.new "child.$n"
    while IFS= read -r line; do
        printf '%s\n' "$line" >> "heard.$n"
        case "$line" in *'"type":"control_request"'*)
            id=${line#*'"request_id":"'}; id=${id%%'"'*}
            kind=${line#*'"subtype":"'}; kind=${kind%%'"'*}
            answer='{}'; [ -e "answer.$kind" ] && answer=$(cat "answer.$kind")
            [ -e mute ] || [ -e "mute.$n" ] || printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" "$answer";;
        esac
    done
    kill $!
    """#

    let folder: URL
    var executable: URL { folder.appendingPathComponent("claude") }

    init(in folder: URL) throws {
        self.folder = folder
        try Self.script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    private func read(_ name: String) -> String { (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    private func number(_ name: String) -> pid_t? { pid_t(read(name).trimmingCharacters(in: .whitespacesAndNewlines)) }

    func set(_ name: String, _ content: String = "") throws { try content.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    func unset(_ name: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    func wasStarted(_ start: Int) -> Bool { number("pid.\(start)") != nil }
    func arguments(_ start: Int = 1) -> [String] { read("arguments.\(start)").split(separator: "\n").map(String.init) }
    func environment(_ start: Int = 1) -> String { read("environment.\(start)") }

    func processes(_ start: Int = 1) async throws -> (claude: pid_t, child: pid_t) {
        try await eventually { number("child.\(start)") != nil }
        return try (#require(number("pid.\(start)")), #require(number("child.\(start)")))
    }

    func heard(_ start: Int = 1) -> [JSON] {
        read("heard.\(start)").split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? JSON }
    }

    /// The IDs of the messages it got.
    func messages(_ start: Int = 1) -> [String] { heard(start).filter { $0["type"] as? String == "user" }.compactMap { $0["uuid"] as? String } }

    func requests(_ kind: String, _ start: Int = 1) -> [JSON] {
        heard(start).compactMap { $0["request"] as? JSON }.filter { $0["subtype"] as? String == kind }
    }

    /// Its answers to what Claude asked, by request.
    func answer(to request: String, _ start: Int = 1) -> JSON? {
        heard(start).compactMap { $0["response"] as? JSON }.last { $0["request_id"] as? String == request }
    }

    func say(_ messages: JSON..., start: Int = 1) throws {
        let handle = try FileHandle(forWritingTo: folder.appendingPathComponent("say.\(start)"))
        defer { try? handle.close() }
        try handle.seekToEnd()
        for message in messages { try handle.write(contentsOf: JSONSerialization.data(withJSONObject: message) + [10]) }
    }

    /// Claude takes a message in and begins to answer it.
    func take(_ id: String, _ text: String = "Hello", start: Int = 1) throws {
        try say(["type": "system", "subtype": "init", "cwd": "/work", "claude_code_version": "2.1.358"],
                ["type": "user", "uuid": id, "isReplay": true, "message": ["role": "user", "content": text]], start: start)
    }

    func write(_ id: String, _ text: String, start: Int = 1) throws {
        try say(["type": "assistant", "uuid": "u-\(id)", "message": ["id": id, "content": [["type": "text", "text": text]]]], start: start)
    }

    func run(_ id: String, _ command: String, start: Int = 1) throws {
        try say(["type": "assistant", "uuid": "u-\(id)", "message": ["id": id, "content": [
            ["type": "tool_use", "id": "call-\(id)", "name": "Bash", "input": ["command": command]]]]], start: start)
    }

    func ask(_ request: String, _ tool: String, _ input: JSON, _ more: JSON = [:], start: Int = 1) throws {
        let content: JSON = ["subtype": "can_use_tool", "tool_name": tool, "tool_use_id": "call-\(request)", "input": input]
        try say(["type": "control_request", "request_id": request, "request": content.merging(more) { $1 }], start: start)
    }

    /// Ends the turn at a usage limit.
    func reachLimit(_ type: String = "five_hour", resetsAt date: Date, start: Int = 1) throws {
        try say(["type": "rate_limit_event", "uuid": "l", "rate_limit_info": ["status": "rejected", "rateLimitType": type, "resetsAt": Int(date.timeIntervalSince1970)]],
                ["type": "assistant", "uuid": "u-limit", "error": "rate_limit",
                 "message": ["id": "limit", "model": "<synthetic>", "content": [["type": "text", "text": "No more for now."]]]],
                ["type": "result", "subtype": "success", "is_error": true, "terminal_reason": "api_error", "result": "No more for now.", "uuid": "r-limit"],
                start: start)
    }

    func finish(start: Int = 1) throws { try say(["type": "result", "subtype": "success", "terminal_reason": "completed"], start: start) }
}

/// The app's side of one connection to a helper.
final class StandInApp: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [Data] = []
    private let requests: AsyncStream<Data>.Continuation
    private let serving: Task<Void, Never>

    init(_ helper: ChatHelper) {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        requests = continuation
        let received = Received()
        serving = Task { await helper.serve(stream) { received.add($0) } }
        received.onLine = { [weak self] line in self?.lock.withLock { self?.lines.append(line) } }
    }

    private final class Received: @unchecked Sendable {
        var onLine: @Sendable (Data) -> Void = { _ in }
        func add(_ line: Data) { onLine(line) }
    }

    var replies: [ChatHelperReply] {
        lock.withLock { lines }.compactMap { try? JSONDecoder().decode(ChatHelperReply.self, from: $0) }
    }
    var states: [HelperCoreState] { lock.withLock { lines }.compactMap { try? JSONDecoder().decode(HelperCoreState.self, from: $0) } }
    var entries: [ChatHelperLog.Entry] { replies.compactMap(\.event) }
    var events: [ConversationEvent] { entries.map(\.event) }
    var records: [ConversationRecord] { events.compactMap { if case .record(let record) = $0 { record } else { nil } } }

    func latest(_ id: String) -> ConversationBody? { records.last { $0.id == id }?.body }
    func waitsUntil(_ id: String) -> Date? { if case .message(let message) = latest(id) { message.waitsUntil } else { nil } }
    var settings: ConversationSettings? { events.reversed().lazy.compactMap { if case .settings(let settings) = $0 { settings } else { nil } }.first }
    func deliveries(_ id: String) -> [ConversationMessage.Delivery?] {
        records.filter { $0.id == id }.map { if case .message(let message) = $0.body { message.delivery } else { nil } }
    }

    func sendLine(_ line: String) { requests.yield(Data(line.utf8)) }
    func send<T: Encodable>(_ request: T) { if let line = try? JSONEncoder().encode(request) { requests.yield(line) } }

    func follow(log: String? = nil, after: Int? = nil) async throws {
        send(ChatHelperRequest(follow: .init(log: log, after: after)))
        try await eventually { self.replies.contains { $0.isCaughtUp == true } }
    }

    func perform(_ command: ConversationCommand, by author: ChatHelperQueue.Author = .user) async throws -> ConversationOutcome {
        let id = UUID()
        send(ChatHelperRequest(perform: .init(id: id, command: command, author: author)))
        try await eventually { self.replies.contains { $0.performed?.id == id } }
        return try #require(replies.lazy.compactMap(\.performed).first { $0.id == id }).outcome
    }

    func send(_ text: String, id: String, afterThisTurn: Bool = false, by author: ChatHelperQueue.Author = .user) async throws -> ConversationOutcome {
        try await perform(.send(id: id, text: text, files: [], images: [], afterThisTurn: afterThisTurn), by: author)
    }

    func disconnect() async {
        requests.finish()
        await serving.value
    }
}

/// What Claude saves about a command that it watches in the background, without its end.
func watchedCommand(after parent: String) -> [[String: Any]] {
    [["type": "assistant", "uuid": "row-w", "parentUuid": parent,
      "message": ["id": "w", "role": "assistant", "content": [["type": "tool_use", "id": "c9", "name": "Monitor", "input": ["description": "Watch the log"]]]]],
     ["type": "user", "uuid": "result-w", "parentUuid": "row-w",
      "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "c9", "content": "Started"]]]],
     ["type": "user", "uuid": "news-w", "parentUuid": "result-w", "origin": ["kind": "task-notification"],
      "message": ["role": "user", "content": "<task-notification><task-id>log</task-id><tool-use-id>c9</tool-use-id><event>A line</event></task-notification>"]]]
}

struct NeverHappened: Error {}

func eventually(within limit: Duration = .seconds(20), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        guard ContinuousClock.now < deadline else { throw NeverHappened() }
        try await Task.sleep(for: .milliseconds(10))
    }
}
