import Foundation

// Payloads of the widest team requests. `NotificationMessage` writes the
// `type` tag beside these keys, so a payload's keys are the request's wire
// keys (frozen by ATTN-2.25); a payload encoded on its own lacks the tag and
// is not a request. Fields a newer CLI added decode with their historical
// defaults when an older CLI omits them.

/// `team_send`: a message to a worktree, provider, or exact agent.
public struct TeamSendRequest: Codable, Sendable, Equatable {
    public var callerWorktree: String
    public var callerAgentID: String?
    public var recipient: String
    public var text: String
    public var priority: TeamInboxPriority

    public init(callerWorktree: String, callerAgentID: String? = nil, recipient: String, text: String,
                priority: TeamInboxPriority) {
        self.callerWorktree = callerWorktree
        self.callerAgentID = callerAgentID
        self.recipient = recipient
        self.text = text
        self.priority = priority
    }

    enum CodingKeys: String, CodingKey {
        case callerWorktree = "caller_worktree"
        case callerAgentID = "caller_agent_id"
        case recipient, text, priority
    }
}

/// `team_reply`: a reply to a stored inbox message.
public struct TeamReplyRequest: Codable, Sendable, Equatable {
    public var callerWorktree: String
    public var callerAgentID: String?
    public var messageID: String
    public var text: String
    public var priority: TeamInboxPriority
    public var fallback: Bool

    public init(callerWorktree: String, callerAgentID: String? = nil, messageID: String, text: String,
                priority: TeamInboxPriority, fallback: Bool = false) {
        self.callerWorktree = callerWorktree
        self.callerAgentID = callerAgentID
        self.messageID = messageID
        self.text = text
        self.priority = priority
        self.fallback = fallback
    }

    enum CodingKeys: String, CodingKey {
        case callerWorktree = "caller_worktree"
        case callerAgentID = "caller_agent_id"
        case messageID = "message_id"
        case text, priority, fallback
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            callerWorktree: try container.decode(String.self, forKey: .callerWorktree),
            callerAgentID: try container.decodeIfPresent(String.self, forKey: .callerAgentID),
            messageID: try container.decode(String.self, forKey: .messageID),
            text: try container.decode(String.self, forKey: .text),
            priority: try container.decode(TeamInboxPriority.self, forKey: .priority),
            fallback: try container.decodeIfPresent(Bool.self, forKey: .fallback) ?? false
        )
    }
}

/// `team_hook`: one provider hook event, answered with rendered hook output.
public struct TeamHookRequest: Codable, Sendable, Equatable {
    public var callerWorktree: String
    public var callerAgentID: String?
    public var runtime: TeamHookRuntime
    public var event: TeamHookEvent
    public var sessionID: String?
    public var paneSessionName: String?
    public var attentionReason: AgentHookAttentionReason?
    /// What the permission prompt asks for, such as "run git push", for the
    /// agent or the subagent that raised it (AGENT-3.65).
    public var attentionAction: String?
    public var contextRequired: Bool?
    public var stopHookActive: Bool
    public var turnID: String?
    public var fallbackReport: AttentionFileRecapEvent?
    public var providerSleepActivity: ProviderSleepActivity?
    /// True on a Claude Stop whose background subagents are still working.
    public var subagentsRunning: Bool {
        get { subagentsRunningFlag == true }
        set { subagentsRunningFlag = newValue ? true : nil }
    }
    /// Absent rather than false so older hosts and fixtures see no new key.
    private var subagentsRunningFlag: Bool?
    /// The native subagent the hook fired in. Set only for hooks that raise or
    /// clear that subagent's own attention (AGENT-3.61).
    public var subagentID: String?
    /// Identifies the tool call that raised or ended the prompt. Nil when the
    /// subagent itself ended.
    public var subagentToolCall: String?
    /// Why that subagent asks the user. Nil when its hook clears a prompt instead.
    /// Separate from `attentionReason`, which an older host would take for the parent's.
    private var subagentReasonValue: String?
    public var subagentAttentionReason: AgentHookAttentionReason? {
        get { subagentReasonValue.flatMap(AgentHookAttentionReason.init(rawValue:)) }
        set { subagentReasonValue = newValue?.rawValue }
    }
    // Unknown reasons from a newer client are neither a raise we understand nor a clear.
    var clearsSubagentAttention: Bool { subagentReasonValue == nil }
    /// Only false confirms no background owner. Nil for unavailable registries and legacy hooks.
    public var agentsInFlight: Bool?
    /// Identifies the agent's own tool call that asks the user or that finished.
    public var toolCall: String?
    /// Identifies one request that both the socket and the file handoff can deliver.
    public var promptID: UUID?
    /// The hook's own clock. A busy host can handle the request after the user answered.
    public var askedAt: Date?
    /// The agent's tool batch or turn is over, so none of its own prompts can still be open.
    public var endsPrompts: Bool?

    public init(callerWorktree: String, callerAgentID: String? = nil, runtime: TeamHookRuntime,
                event: TeamHookEvent, sessionID: String?, paneSessionName: String?,
                attentionReason: AgentHookAttentionReason? = nil, stopHookActive: Bool = false,
                providerSleepActivity: ProviderSleepActivity? = nil, turnID: String? = nil, fallbackReport: AttentionFileRecapEvent? = nil,
                subagentsRunning: Bool = false, contextRequired: Bool? = nil,
                subagentID: String? = nil, subagentToolCall: String? = nil,
                subagentAttentionReason: AgentHookAttentionReason? = nil, agentsInFlight: Bool? = nil,
                attentionAction: String? = nil, toolCall: String? = nil, promptID: UUID? = nil, askedAt: Date? = nil,
                endsPrompts: Bool? = nil) {
        self.callerWorktree = callerWorktree
        self.callerAgentID = callerAgentID
        self.runtime = runtime
        self.event = event
        self.sessionID = sessionID
        self.paneSessionName = paneSessionName
        self.attentionReason = attentionReason
        self.attentionAction = attentionAction
        self.contextRequired = contextRequired
        self.stopHookActive = stopHookActive
        self.turnID = turnID
        self.fallbackReport = fallbackReport
        self.providerSleepActivity = providerSleepActivity
        self.subagentsRunning = subagentsRunning
        self.subagentID = subagentID
        self.subagentToolCall = subagentToolCall
        self.subagentReasonValue = subagentAttentionReason?.rawValue
        self.agentsInFlight = agentsInFlight
        self.toolCall = toolCall
        self.promptID = promptID
        self.askedAt = askedAt
        self.endsPrompts = endsPrompts
    }

    enum CodingKeys: String, CodingKey {
        case callerWorktree = "caller_worktree"
        case callerAgentID = "caller_agent_id"
        case runtime, event
        case sessionID = "session_id"
        case paneSessionName = "pane_session_name"
        case attentionReason = "attention_reason"
        case attentionAction = "attention_action"
        case contextRequired = "context_required"
        case stopHookActive = "stop_hook_active"
        case turnID = "turn_id"
        case fallbackReport = "fallback_report"
        case providerSleepActivity = "provider_sleep_activity"
        case subagentsRunningFlag = "subagents_running"
        case subagentID = "subagent_id"
        case subagentToolCall = "subagent_tool_call"
        case subagentReasonValue = "subagent_attention_reason"
        case agentsInFlight = "agents_in_flight"
        case toolCall = "tool_call"
        case promptID = "prompt_id"
        case askedAt = "asked_at"
        case endsPrompts = "ends_prompts"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            callerWorktree: try container.decode(String.self, forKey: .callerWorktree),
            callerAgentID: try container.decodeIfPresent(String.self, forKey: .callerAgentID),
            runtime: try container.decode(TeamHookRuntime.self, forKey: .runtime),
            event: try container.decode(TeamHookEvent.self, forKey: .event),
            sessionID: try container.decodeIfPresent(String.self, forKey: .sessionID),
            paneSessionName: try container.decodeIfPresent(String.self, forKey: .paneSessionName),
            // New enum strings are optional evidence; malformed field types still throw.
            attentionReason: try container.decodeIfPresent(String.self, forKey: .attentionReason)
                .flatMap(AgentHookAttentionReason.init(rawValue:)),
            stopHookActive: try container.decodeIfPresent(Bool.self, forKey: .stopHookActive) ?? false,
            providerSleepActivity: try container.decodeIfPresent(String.self, forKey: .providerSleepActivity)
                .flatMap(ProviderSleepActivity.init(rawValue:)),
            turnID: try container.decodeIfPresent(String.self, forKey: .turnID),
            fallbackReport: try container.decodeIfPresent(AttentionFileRecapEvent.self, forKey: .fallbackReport),
            subagentsRunning: try container.decodeIfPresent(Bool.self, forKey: .subagentsRunningFlag) ?? false,
            contextRequired: try container.decodeIfPresent(Bool.self, forKey: .contextRequired),
            subagentID: try container.decodeIfPresent(String.self, forKey: .subagentID),
            subagentToolCall: try container.decodeIfPresent(String.self, forKey: .subagentToolCall),
            agentsInFlight: try container.decodeIfPresent(Bool.self, forKey: .agentsInFlight),
            attentionAction: try container.decodeIfPresent(String.self, forKey: .attentionAction),
            toolCall: try container.decodeIfPresent(String.self, forKey: .toolCall),
            promptID: try container.decodeIfPresent(UUID.self, forKey: .promptID),
            askedAt: try container.decodeIfPresent(Date.self, forKey: .askedAt),
            endsPrompts: try container.decodeIfPresent(Bool.self, forKey: .endsPrompts)
        )
        subagentReasonValue = try container.decodeIfPresent(String.self, forKey: .subagentReasonValue)
    }
}

/// `provider_activity`: one-way provider sleep evidence.
public struct ProviderActivityRequest: Codable, Sendable, Equatable {
    public var callerWorktree: String
    public var runtime: TeamHookRuntime
    public var sessionID: String?
    public var paneSessionName: String?
    public var activity: ProviderSleepActivity

    public init(callerWorktree: String, runtime: TeamHookRuntime, sessionID: String?, paneSessionName: String?,
                activity: ProviderSleepActivity) {
        self.callerWorktree = callerWorktree
        self.runtime = runtime
        self.sessionID = sessionID
        self.paneSessionName = paneSessionName
        self.activity = activity
    }

    enum CodingKeys: String, CodingKey {
        case callerWorktree = "caller_worktree"
        case runtime
        case sessionID = "session_id"
        case paneSessionName = "pane_session_name"
        case activity = "provider_sleep_activity"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            callerWorktree: try container.decode(String.self, forKey: .callerWorktree),
            runtime: try container.decode(TeamHookRuntime.self, forKey: .runtime),
            sessionID: try container.decodeIfPresent(String.self, forKey: .sessionID),
            paneSessionName: try container.decodeIfPresent(String.self, forKey: .paneSessionName),
            // A missing or unrecognized value must keep the provider awake.
            activity: (try? container.decode(ProviderSleepActivity.self, forKey: .activity)) ?? .unknown
        )
    }
}
