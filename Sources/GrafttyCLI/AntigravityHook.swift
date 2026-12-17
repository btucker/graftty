import Foundation
import GrafttyKit

/// Adapts the AGY hook contract to Graftty's provider-independent lifecycle.
/// https://antigravity.google/docs/hooks
struct AntigravityHook {
    let event: TeamHookEvent
    let sessionID: String
    let workingDirectory: String?
    let prompt: String?
    let turnID: String?
    let fullyIdle: Bool
    let isFirstInvocation: Bool

    init?(event: TeamHookEvent, payload: [String: Any]) {
        guard let sessionID = payload["conversationId"] as? String,
              UUID(uuidString: sessionID) != nil else { return nil }
        let firstInvocation: Bool
        switch event {
        case .sessionStart:
            firstInvocation = true
        case .userPromptSubmit:
            // Protojson omits zero-valued proto3 integers, so invocation 0 arrives without `invocationNum`.
            if let raw = payload["invocationNum"] {
                guard let invocation = raw as? Int, invocation >= 0 else { return nil }
                firstInvocation = invocation == 0
            } else {
                firstInvocation = true
            }
        case .preToolUse, .postToolUse:
            guard AgentHookAttentionClassifier.isAntigravityQuestion(payload),
                  (payload["rootConversationId"] as? String ?? sessionID) == sessionID,
                  (payload["parentConversationId"] as? String ?? "").isEmpty else { return nil }
            firstInvocation = false
        case .stop:
            // Protojson omits `fullyIdle: false`; require at least one Stop-specific field.
            guard payload["fullyIdle"] is Bool
                || payload["executionNum"] is Int
                || payload["terminationReason"] is String else { return nil }
            firstInvocation = false
        default:
            return nil
        }
        self.event = event
        self.sessionID = sessionID
        self.isFirstInvocation = firstInvocation
        let cwd = (payload["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let workspace = (payload["workspacePaths"] as? [String])?.first(where: { !$0.isEmpty })
        workingDirectory = cwd ?? workspace
        // AGENT-6.179: a delivered message starts a turn that repeats the old prompt.
        prompt = event == .userPromptSubmit && firstInvocation && !Self.startedWithoutUserInput(payload)
            ? payload["lastUserInput"] as? String : nil
        turnID = (payload["executionNum"] as? Int).map { "execution:\($0)" }
        fullyIdle = payload["fullyIdle"] as? Bool ?? (event != .stop)
    }

    enum RegistrationResult: Equatable {
        case newlyRegistered
        case alreadyRegistered
        case unavailable
    }

    /// Maps `PreInvocation` to the provider-independent lifecycle event:
    /// invocation 0 — or the first hook ever observed for an unregistered
    /// process (when AGY finished loading hooks after Turn 1 started) —
    /// runs as a turn start (`.userPromptSubmit`), while later invocations in
    /// the same turn report busy activity (`.preToolUse`) without re-injecting
    /// turn-start context or re-recording the prompt.
    func effectiveEvent(registration: RegistrationResult) -> TeamHookEvent {
        if event == .userPromptSubmit && !isFirstInvocation {
            return registration == .newlyRegistered ? .userPromptSubmit : .preToolUse
        }
        return event
    }

    /// Whether the transcript step that began this turn is something other than
    /// user input. AGY counts `initialNumSteps` before it adds hook-injected
    /// steps, so the last counted step is the one that began the turn. An
    /// unreadable transcript counts as user input.
    private static func startedWithoutUserInput(_ payload: [String: Any]) -> Bool {
        guard let path = payload["transcriptPath"] as? String,
              let count = payload["initialNumSteps"] as? Int, count > 0,
              let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        // The step is at or near the end; a longer final step counts as user input.
        let tailBytes: UInt64 = 1 << 20
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > tailBytes ? size - tailBytes : 0)
        let tail = (try? handle.readToEnd()) ?? Data()
        for line in tail.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let step = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let index = step["step_index"] as? Int else { continue }
            if index == count - 1 { return step["type"] as? String != "USER_INPUT" }
            if index < count - 1 { return false }
        }
        return false
    }

    static func output(_ output: String, event: TeamHookEvent) -> String {
        if event == .stop { return #"{"decision":"allow"}"# }
        guard let body = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let hook = body["hookSpecificOutput"] as? [String: Any],
              let context = hook["additionalContext"] as? String,
              !context.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: [
                  "injectSteps": [["systemMessage": ["systemMessage": context]]]
              ]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Registers or refreshes presence for this conversation and returns
    /// whether this AGY process had already registered on this pane.
    @discardableResult
    func register(worktree: String, pane: String, pid: Int32) -> RegistrationResult {
        guard let resolved = TeamPresenceResolution.resolveTeamAndWorktree(worktreePath: worktree),
              let start = ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) else { return .unavailable }
        let storage = TeamPresenceStorage(rootDirectory: TeamPresenceStorage.defaultRoot())
        let teamID = TeamLookup.id(of: resolved.team)
        return register(
            worktree: worktree,
            pane: pane,
            pid: pid,
            teamID: teamID,
            startTimeMicroseconds: start,
            storage: storage
        ) {
            AntigravityServerBinder().bind(pid: pid, conversationID: sessionID)
        }
    }

    @discardableResult
    func register(
        worktree: String,
        pane: String,
        pid: Int32,
        teamID: String,
        startTimeMicroseconds start: Int64,
        storage: TeamPresenceStorage,
        bindTransport: () -> TeamAgentTransport?
    ) -> RegistrationResult {
        let existing = try? storage.read(teamID: teamID, worktree: worktree,
            runtime: .antigravity, paneSessionName: pane)
        let sameProcess = existing?.pid == pid && existing?.processStartTimeMicroseconds == start
        // Subagents run inside the same AGY process with their own conversation IDs.
        // Once this process is registered on the pane, do not let a mid-turn hook from
        // another conversation overwrite the primary conversation's presence or
        // re-promote a later invocation to a turn start.
        if sameProcess && !isFirstInvocation && existing?.runtimeSessionID != sessionID {
            return .alreadyRegistered
        }
        let unchanged = sameProcess && existing?.runtimeSessionID == sessionID
        // A bound server stays valid for the life of the process and conversation.
        // An unbound session probes again at each turn start. A process launched
        // without the wrapper has no credential, so its probe returns at once.
        let transport = (unchanged ? existing?.transport : nil) ?? bindTransport()
        guard !unchanged || existing?.transport != transport else {
            return .alreadyRegistered
        }
        do {
            // One file per pane is replaced when AGY switches conversations.
            try storage.write(.init(teamID: teamID, worktree: worktree, runtime: .antigravity,
                paneSessionName: pane, pid: pid, processStartTimeMicroseconds: start,
                registeredAt: unchanged ? existing?.registeredAt ?? Date() : Date(),
                runtimeSessionID: sessionID, transport: transport))
            return sameProcess ? .alreadyRegistered : .newlyRegistered
        } catch {
            return .unavailable
        }
    }

    static func matchesProviderProcess(executablePath: String?, processName: String?) -> Bool {
        let target = TeamHookRuntime.antigravity.executable
        if let processName, processName == target { return true }
        guard let executablePath, !executablePath.isEmpty else { return false }
        let base = URL(fileURLWithPath: executablePath).lastPathComponent
        // Auto-updates replace the binary on disk (e.g. `agy.old`, `agy (deleted)`),
        // leaving a suffixed or unlinked path on the still-running process.
        return base == target
            || base.hasPrefix(target + ".")
            || base.hasPrefix(target + " ")
            || base.hasPrefix(target + "-")
    }

    static func providerPID(start: Int32 = ProcessInfo.processInfo.processIdentifier) -> Int32? {
        var entry = ProcessAncestryReader.entry(forPID: start)
        for _ in 0..<16 {
            guard let parent = entry?.parentPID, parent > 1 else { return nil }
            let parentEntry = ProcessAncestryReader.entry(forPID: parent)
            if matchesProviderProcess(executablePath: nil, processName: parentEntry?.processName) {
                return parent
            }
            let path = SleepProcessReader.executable(pid: parent)
            if matchesProviderProcess(executablePath: path, processName: nil) { return parent }
            entry = parentEntry
        }
        return nil
    }
}
