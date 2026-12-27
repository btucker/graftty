import Foundation
import GrafttyProtocol

/// Explain more on a client becomes an ordinary send-pane request on the host,
/// so both the Mac and headless hosts type into the pane the way `graftty pane send` does.
/// @spec AGENT-3.40: When a client asks a host to explain a stopped agent's question, the host shall type the catch-up prompt into that agent's pane and submit it, and shall refuse a pane it cannot find or one waiting at its harness's own prompt.
public enum AttentionExplainDelivery {
    /// Reads the platform's live state, so the pane index and the send it
    /// addresses come from the same main-actor turn.
    @MainActor
    public static func deliver(worktreeID: String, paneID: String,
                               platform: any ControlPlatform) async -> WorktreeManagementResponse {
        guard await platform.drainAttentionHandoff() else { return AttentionPaneInput.drainFailure }
        return await AttentionPaneInput.submit(AttentionExplainPrompt.text, worktreeID: worktreeID, paneID: paneID, platform: platform)
    }
}

/// Guards against duplicate or concurrent delivery of an answer for the same
/// `(worktreeID, paneID, occurrence)` before the asking agent's progress hook
/// clears `unseenAgentStop`. Shared across local CLI, remote WebRTC/SSH,
/// and Watch/iPhone answer paths.
@MainActor
public final class AttentionAnswerDeduplicator {
    public struct Key: Hashable, Sendable {
        public let worktreeID: String
        public let paneID: String
        public let occurrence: SidebarAttentionOccurrence

        public init(worktreeID: String, paneID: String, occurrence: SidebarAttentionOccurrence) {
            self.worktreeID = worktreeID
            self.paneID = paneID
            self.occurrence = occurrence
        }
    }

    private var inFlight: Set<Key> = []
    private var accepted: [Key: String] = [:]

    nonisolated public init() {}

    /// Runs `deliver` at most once per `(worktreeID, paneID, occurrence)`.
    /// - When `allowIdempotentRepeat` is true (Watch/phone retry transports),
    ///   an exact repeat of an already-accepted answer returns `.ok` without
    ///   re-delivering.
    /// - Concurrent in-flight calls and differing (or non-idempotent) repeats
    ///   fail closed with `code: "already-answered"`.
    public func run(
        worktreeID: String,
        paneID: String,
        occurrence: SidebarAttentionOccurrence,
        payload: String,
        allowIdempotentRepeat: Bool = false,
        activeOccurrences: () -> Set<SidebarAttentionOccurrence> = { [] },
        deliver: () async -> WorktreeManagementResponse
    ) async -> WorktreeManagementResponse {
        let key = Key(worktreeID: worktreeID, paneID: paneID, occurrence: occurrence)
        if let prior = accepted[key] {
            if allowIdempotentRepeat, prior == payload { return .ok }
            return .error(
                code: "already-answered",
                message: "An answer was already submitted. Refresh the inbox.",
                forceAllowed: false,
                shortStatus: nil
            )
        }
        guard inFlight.insert(key).inserted else {
            return .error(
                code: "already-answered",
                message: "An answer was already submitted. Refresh the inbox.",
                forceAllowed: false,
                shortStatus: nil
            )
        }
        defer { inFlight.remove(key) }
        let result = await deliver()
        if result == .ok {
            if accepted.count >= 100 {
                let active = activeOccurrences()
                accepted = accepted.filter { active.contains($0.key.occurrence) }
            }
            accepted[key] = payload
        }
        return result
    }
}

/// Outcome of attempting to deliver an agent-attributed Attention answer
/// through an isolated native agent channel (bypassing the terminal PTY).
public enum AttributedAnswerChannelResult: Sendable, Equatable {
    case delivered
    case unavailable
    case failed(String)
}

/// An answer picked or typed in Context becomes one submitted line in the
/// asking agent's pane, only while its question is still the one pending.
/// @spec AGENT-3.50
public enum AttentionAnswerDelivery {
    public static let maxLength = 2000

    /// A line break would submit early and other control keys (Tab, Escape,
    /// Ctrl-C) would act on the agent's input, so each becomes a word break.
    /// Format characters such as an emoji's zero-width joiner are kept.
    private static let breaks: CharacterSet = {
        var set = CharacterSet.newlines
        set.insert(charactersIn: Unicode.Scalar(UInt8(0x00))...Unicode.Scalar(UInt8(0x1F)))
        set.insert(charactersIn: Unicode.Scalar(UInt8(0x7F))...Unicode.Scalar(UInt8(0x9F)))
        return set
    }()

    @MainActor
    public static func deliver(
        worktreeID: String,
        paneID: String,
        occurrence: SidebarAttentionOccurrence,
        text: String,
        sender: String? = nil,
        allowIdempotentRepeat: Bool = false,
        platform: any ControlPlatform
    ) async -> WorktreeManagementResponse {
        guard await platform.drainAttentionHandoff() else { return AttentionPaneInput.drainFailure }
        let worktree = platform.state.worktree(forPath: worktreeID)
        guard let stop = worktree?.unseenAgentStop, stop.question != nil, stop.occurrence == occurrence else {
            return .error(code: "occurrence-changed", message: "This request has changed or already cleared.", forceAllowed: false, shortStatus: nil)
        }
        // Only the agent that asked reads the answer; another pane may be a shell that would run it.
        // An agent that stopped outside any Graftty pane has no pane to verify, so it is refused too.
        guard let asker = stop.paneSlotID else {
            return .error(code: "not-found", message: "This agent isn't in a Graftty pane. Answer in its terminal.", forceAllowed: false, shortStatus: nil)
        }
        guard let slot = worktree?.paneSlot(forSessionName: paneID), slot.id.uuidString == asker else {
            return .error(code: "not-found", message: "This agent's pane is no longer open.", forceAllowed: false, shortStatus: nil)
        }
        guard worktree?.promptOwnsInput(in: slot) != true else {
            return .error(code: "agent-prompting", message: "This agent is waiting at a prompt. Open it to answer.", forceAllowed: false, shortStatus: nil)
        }
        guard let payload = formatAnswer(text, sender: sender) else {
            return .error(code: "empty-answer", message: "Type an answer first.", forceAllowed: false, shortStatus: nil)
        }
        let attributed: (sender: String, plainText: String)?
        if let sender {
            attributed = (normalizeLine(sender), normalizeLine(text))
        } else if let extracted = extractAttributedEnvelope(payload) {
            attributed = extracted
        } else {
            attributed = nil
        }

        return await platform.attentionAnswerDeduplicator.run(
            worktreeID: worktreeID,
            paneID: paneID,
            occurrence: occurrence,
            payload: payload,
            allowIdempotentRepeat: allowIdempotentRepeat,
            activeOccurrences: {
                Set(platform.state.repos.flatMap(\.worktrees).compactMap { $0.unseenAgentStop?.occurrence })
            },
            deliver: {
                if let attributed {
                    switch await platform.deliverAttributedAttentionAnswer(
                        worktreeID: worktreeID,
                        paneID: paneID,
                        sender: attributed.sender,
                        formattedEnvelope: payload,
                        plainText: attributed.plainText
                    ) {
                    case .delivered:
                        return .ok
                    case .failed(let message):
                        return .error(code: "explain-failed", message: message, forceAllowed: false, shortStatus: nil)
                    case .unavailable:
                        break
                    }
                    // Re-verify live state after the async native-channel probe before falling back to PTY.
                    guard await platform.drainAttentionHandoff() else { return AttentionPaneInput.drainFailure }
                    guard let liveWorktree = platform.state.worktree(forPath: worktreeID),
                          let liveStop = liveWorktree.unseenAgentStop,
                          liveStop.question != nil,
                          liveStop.occurrence == occurrence,
                          let liveSlot = liveWorktree.paneSlot(forSessionName: paneID),
                          liveSlot == slot,
                          liveStop.paneSlotID == liveSlot.id.uuidString else {
                        return .error(code: "occurrence-changed", message: "This request has changed or already cleared.", forceAllowed: false, shortStatus: nil)
                    }
                }
                return await AttentionPaneInput.submit(payload, worktreeID: worktreeID, paneID: paneID, platform: platform)
            }
        )
    }

    /// True when `text` is a single-line Graftty `xml-v1` peer message envelope
    /// (for example, pre-wrapped by a remote Mac forwarding a CLI answer).
    public static func isPeerEnvelope(_ text: String) -> Bool {
        extractAttributedEnvelope(text) != nil
    }

    /// Extracts `(sender, plainText)` when `text` is a complete single-line
    /// `<graftty-peer-message ... graftty-history-encoding="xml-v1">...</graftty-peer-message>`.
    public static func extractAttributedEnvelope(_ text: String) -> (sender: String, plainText: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<graftty-peer-message"),
              trimmed.hasSuffix("</graftty-peer-message>"),
              trimmed.contains("graftty-history-encoding=\"xml-v1\"") else {
            return nil
        }
        let parts = WorktreePromptContent.parts(in: trimmed)
        guard parts.count == 1, case .agent(let agent) = parts[0].source else { return nil }
        return (agent ?? "graftty-cli", parts[0].text)
    }

    public static func normalizeLine(_ text: String) -> String {
        text.components(separatedBy: breaks)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Escapes `&`, `"`, `<`, `>` for XML attribute values and element text so
    /// `WorktreePromptContent` decodes the body back faithfully and literal closing
    /// tags inside an answer can never break out of `<graftty-peer-message>`.
    public static func escapeXML(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Escapes `value` character-by-character so the escaped output never exceeds
    /// `limit` characters and never splits an XML entity.
    private static func escapedPrefix(_ value: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        var output = ""
        output.reserveCapacity(min(value.count, limit))
        var used = 0
        for ch in value {
            let piece: String
            switch ch {
            case "&": piece = "&amp;"
            case "\"": piece = "&quot;"
            case "<": piece = "&lt;"
            case ">": piece = "&gt;"
            default: piece = String(ch)
            }
            if used + piece.count > limit { break }
            output += piece
            used += piece.count
        }
        return output
    }

    /// Formats an answer into one line bounded to `maxLength` characters.
    /// Human UI clicks pass `sender == nil` and stay plain text. CLI/agent
    /// answers pass a non-nil `sender` and are wrapped in a single-line
    /// `<graftty-peer-message ...>` envelope (truncating the body before
    /// wrapping so `</graftty-peer-message>` is never clipped) so
    /// `WorktreeHistory.UserInput` always records `.agent` provenance (`CONTEXT-115`).
    public static func formatAnswer(_ text: String, sender: String? = nil) -> String? {
        let line = normalizeLine(text)
        guard !line.isEmpty else { return nil }
        guard let sender else {
            return String(line.prefix(maxLength))
        }
        let cleanSender = normalizeLine(sender)
        let escapedSender = escapedPrefix(cleanSender, limit: 256)
        let agentAttr = escapedSender.isEmpty ? "" : " agent=\"\(escapedSender)\""
        let openTag = "<graftty-peer-message\(agentAttr) graftty-history-encoding=\"xml-v1\">"
        let closeTag = "</graftty-peer-message>"
        let bodyBudget = max(0, maxLength - openTag.count - closeTag.count)
        let escapedBody = escapedPrefix(line, limit: bodyBudget)
        guard !escapedBody.isEmpty else { return nil }
        return openTag + escapedBody + closeTag
    }

    /// Canonical sender string for CLI/agent answers (always non-empty so
    /// answers are never misattributed as human words).
    public static func cliSender(callerWorktree: String?, callerAgentID: String?) -> String {
        let worktree = callerWorktree.map(normalizeLine) ?? ""
        let agent = callerAgentID.map(normalizeLine) ?? ""
        if !worktree.isEmpty && !agent.isEmpty { return "\(worktree)#\(agent)" }
        if !worktree.isEmpty { return worktree }
        if !agent.isEmpty { return agent }
        return "graftty-cli"
    }
}

/// Typing into a stopped agent goes through the same send-pane request as `graftty pane send`.
enum AttentionPaneInput {
    static var drainFailure: WorktreeManagementResponse {
        .error(code: "agent-prompting", message: "Could not check pending prompts. Open the terminal to answer.",
               forceAllowed: false, shortStatus: nil)
    }

    @MainActor
    static func submit(_ text: String, worktreeID: String, paneID: String,
                       platform: any ControlPlatform) async -> WorktreeManagementResponse {
        guard let worktree = platform.state.worktree(forPath: worktreeID),
              let slot = worktree.paneSlot(forSessionName: paneID),
              let index = worktree.splitTree.allLeaves.firstIndex(of: slot) else {
            return .error(code: "not-found", message: "This agent's pane is no longer open.", forceAllowed: false, shortStatus: nil)
        }
        // A permission or question prompt owns the input: Enter would answer it.
        guard !worktree.promptOwnsInput(in: slot) else {
            return .error(code: "agent-prompting", message: "This agent is waiting at a prompt. Open it to answer.", forceAllowed: false, shortStatus: nil)
        }
        // Claude and Codex classify a fast text + Return as a multiline paste, which
        // leaves a longer answer unsent in the input box. Frame only the sanitized
        // answer or fixed prompt so Return is unambiguously outside the paste, even
        // in a single PTY write.
        let stop = worktree.unseenAgentStop
        let input: String
        switch stop?.paneSlotID == slot.id.uuidString ? stop?.agentName : nil {
        case TeamHookRuntime.claude.displayName: input = claudePastes(text).map(bracketedPaste).joined()
        case TeamHookRuntime.codex.displayName: input = bracketedPaste(text)
        default: input = text
        }
        let message = NotificationMessage.sendPane(path: worktreeID, index: index + 1, text: input, pressEnter: true)
        switch await platform.handlePlatformRequest(message) {
        case .ok?: return .ok
        case .error(let message)?:
            return .error(code: "explain-failed", message: message, forceAllowed: false, shortStatus: nil)
        default:
            return .error(code: "explain-failed", message: "The host couldn't type into this pane.", forceAllowed: false, shortStatus: nil)
        }
    }

    private static func bracketedPaste(_ text: String) -> String { "\u{1B}[200~\(text)\u{1B}[201~" }

    private static let claudeImageExtensions = [".png", ".jpg", ".jpeg", ".gif", ".webp"]

    /// Claude 2.1.357 wraps one paste over 800 UTF-16 units in `<pasted_content>`, so it
    /// would not read the answer as the user's words, and history would record the wrapper
    /// around an agent's envelope as user input. Shorter consecutive pastes arrive as typed text.
    /// It also looks for an image when a paste, or a path inside it, ends in an image extension,
    /// and ignores the Return that arrives meanwhile. A break inside the extension keeps it text.
    private static func claudePastes(_ text: String, limit: Int = 500) -> [String] {
        var pastes = [""]
        var used = 0
        for character in text {
            let units = character.utf16.count
            let tail = (pastes[pastes.count - 1].suffix(4) + String(character)).lowercased()
            if used > 0, used + units > limit || claudeImageExtensions.contains(where: tail.hasSuffix) {
                pastes.append("")
                used = 0
            }
            pastes[pastes.count - 1].append(character)
            used += units
        }
        return pastes
    }
}
