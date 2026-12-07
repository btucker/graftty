import Foundation
import GrafttyProtocol

/// The `graftty team hook claude chat-permission` loop. It registers the tool
/// call with the host, then polls until Chat decides, the terminal answers,
/// or time runs out. Every outcome but a decision prints nothing, which
/// leaves the terminal's dialog in charge.
///
/// Claude does not cancel the hook when its dialog is answered in the
/// terminal, so the hook watches the session's status: once it has shown the
/// dialog (`waiting`) and moved on, or gone idle, the request is moot. The
/// plugin runs the hook from a shell list, so the session is found by its id,
/// not by the hook's parent.
public struct ClaudeChatPermissionHook {
    static let pollInterval: TimeInterval = 0.5
    /// Under the 600 s timeout in the plugin's hooks.json.
    static let timeout: TimeInterval = 590
    static let inputValueLimit = 4_096
    /// Prompts whose answer Chat cannot show: a question's choices and a plan.
    static let terminalOnlyTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

    private let send: (NotificationMessage) throws -> ResponseMessage
    private let sleep: (TimeInterval) -> Void
    private let now: () -> Date
    private let parentPID: () -> Int32
    private let sessionStatus: (String) -> ClaudeSessionStatus.Status?

    /// The hook's parent is the Claude process that asked.
    public init(send: @escaping (NotificationMessage) throws -> ResponseMessage) {
        self.init(send: send, sessionStatus: Self.sessionStatus(in: ClaudePeerSessionRegistry.defaultDirectory()))
    }

    /// The status of the live Claude process running a session.
    static func sessionStatus(in directory: URL) -> (String) -> ClaudeSessionStatus.Status? {
        { sessionID in
            ClaudeSessionStatus.find(sessionID: sessionID, in: directory, isAlive: TeamPresenceMonitor.kernelIsAlive)?.status
        }
    }

    init(
        send: @escaping (NotificationMessage) throws -> ResponseMessage,
        sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        now: @escaping () -> Date = Date.init,
        parentPID: @escaping () -> Int32 = { getppid() },
        sessionStatus: @escaping (String) -> ClaudeSessionStatus.Status?
    ) {
        self.send = send
        self.sleep = sleep
        self.now = now
        self.parentPID = parentPID
        self.sessionStatus = sessionStatus
    }

    public static func isEnabled(environment: [String: String]) -> Bool {
        environment["GRAFTTY_DISABLE_AGENT_HOOKS"] != "1" && environment["GRAFTTY_SOCK"]?.isEmpty == false
    }

    /// The registration for a hook payload, or nil when it is not a tool call.
    public static func request(
        payload: [String: Any], paneSessionName: String?, hookPID: Int32,
        requestID: String = UUID().uuidString, secret: String = makeSecret()
    ) -> ChatPermissionRequest? {
        guard let sessionID = payload["session_id"] as? String, !sessionID.isEmpty,
              let toolName = payload["tool_name"] as? String,
              !terminalOnlyTools.contains(toolName) else { return nil }
        let input = (payload["tool_input"] as? [String: Any] ?? [:])
            .compactMapValues { ($0 as? String).map { String($0.prefix(inputValueLimit)) } }
        return ChatPermissionRequest(requestID: requestID, secret: secret, sessionID: sessionID,
                                     paneSessionName: paneSessionName, toolName: toolName,
                                     toolInput: input, hookPID: hookPID)
    }

    /// 32 random bytes as hex.
    public static func makeSecret() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
            .joined()
    }

    /// What the hook prints for a released decision, or nil to print nothing.
    public static func output(for state: ChatPermissionState) -> String? {
        var decision: [String: String]
        switch state {
        case .allow: decision = ["behavior": "allow"]
        case .deny(let message): decision = ["behavior": "deny", "message": message]
        case .unsupported, .pending, .gone: return nil
        }
        let object: [String: Any] = [
            "hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision],
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) }
    }

    public func run(payload: [String: Any], environment: [String: String],
                    paneSessionName: String?, hookPID: Int32) -> String? {
        guard Self.isEnabled(environment: environment),
              let request = Self.request(payload: payload, paneSessionName: paneSessionName, hookPID: hookPID)
        else { return nil }
        return run(request)
    }

    public func run(_ request: ChatPermissionRequest) -> String? {
        guard (try? send(.chatPermissionRegister(request))) == .chatPermission(.pending) else { return nil }
        let parent = parentPID()
        let deadline = now().addingTimeInterval(Self.timeout)
        var dialogShown = false
        while true {
            sleep(Self.pollInterval)
            guard now() < deadline, parentPID() == parent else { break }
            let status = sessionStatus(request.sessionID)
            if status == .idle || (dialogShown && status == .busy) { break }
            if status == .waiting { dialogShown = true }
            guard case .chatPermission(let state)? = try? send(
                .chatPermissionPoll(requestID: request.requestID, secret: request.secret)
            ) else { break }
            if state != .pending { return Self.output(for: state) }
        }
        withdraw(request)
        return nil
    }

    /// Best effort, also called from the CLI's signal handler.
    public func withdraw(_ request: ChatPermissionRequest) {
        _ = try? send(.chatPermissionWithdraw(requestID: request.requestID, secret: request.secret))
    }
}
