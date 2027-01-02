import Foundation
import GrafttyProtocol

/// How Graftty starts a Claude that it talks to directly, and what it does with each kind of message.
enum ClaudeStream {
    enum Disposition: Equatable {
        case shown
        case hidden(String)
        /// It appears as something Chat can't show.
        case notSupported
    }

    static let environment = [
        "CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS": "1",
        "CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING": "true",
        "GRAFTTY_CHAT_DIRECT": "1",
    ]

    static let forbiddenMode = "bypassPermissions"
    static let modes: [ConversationChoice] = [
        .init(id: "default", label: "Ask first"), .init(id: "acceptEdits", label: "Accept edits"),
        .init(id: "plan", label: "Plan first"), .init(id: "auto", label: "Auto"),
    ]
    /// Without it, Claude starts in the forbidden mode when that is the default in the user's settings.
    private static let settings = #"{"permissions":{"disableBypassPermissionsMode":"disable"}}"#

    static func launchArguments(sessionID: String, resume: Bool, model: String?, effort: String?, mode: String?) -> [String] {
        ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--include-partial-messages", "--verbose",
         "--permission-prompt-tool", "stdio", "--prompt-suggestions", "true", "--replay-user-messages",
         "--settings", settings, resume ? "--resume" : "--session-id", sessionID] + choices(model: model, effort: effort, mode: mode)
    }

    static func terminalArguments(sessionID: String, resume: Bool, model: String?, effort: String?, mode: String?) -> [String] {
        [resume ? "--resume" : "--session-id", sessionID] + choices(model: model, effort: effort, mode: mode)
    }

    private static func choices(model: String?, effort: String?, mode: String?) -> [String] {
        var arguments: [String] = []
        if let model { arguments += ["--model", model] }
        if let effort { arguments += ["--effort", effort] }
        if let mode, mode != forbiddenMode { arguments += ["--permission-mode", mode] }
        return arguments
    }

    /// By type, and for system messages also by subtype.
    static let messages: [String: Disposition] = [
        "assistant": .shown,
        "user": .shown,
        "result": .shown,
        "stream_event": .shown,
        "control_response": .shown,
        "control_request": .shown,
        "control_cancel_request": .shown,
        "prompt_suggestion": .shown,
        "conversation_reset": .shown,
        "system/init": .shown,
        "system/status": .shown,
        "system/commands_changed": .shown,
        "system/task_started": .shown,
        "system/task_updated": .shown,
        "system/task_notification": .shown,
        "system/background_tasks_changed": .shown,
        "system/compact_boundary": .shown,
        "system/api_retry": .shown,
        "system/informational": .shown,
        "system/local_command_output": .shown,
        "system/model_refusal_fallback": .shown,
        "system/model_refusal_no_fallback": .shown,
        "system/session_writes_lost": .shown,
        "active_goal": .hidden("Chat has no place for goals yet."),
        "auth_status": .hidden("Signing in happens in the terminal, and a turn that needs it says so."),
        "command_lifecycle": .hidden("It is not documented, and the returned message says the same."),
        "keep_alive": .hidden("It only keeps the connection open."),
        "rate_limit_event": .hidden("A turn that a limit stops says so."),
        "tool_progress": .hidden("The step already shows that it runs."),
        "tool_use_summary": .hidden("The steps are shown themselves."),
        "system/control_request_progress": .hidden("The request stays open until its answer."),
        "system/elicitation_complete": .hidden("Its request is not supported."),
        "system/files_persisted": .hidden("It is about Claude's own storage."),
        "system/hook_started": .hidden("Hooks are the user's own setup."),
        "system/hook_progress": .hidden("Hooks are the user's own setup."),
        "system/hook_response": .hidden("Hooks are the user's own setup."),
        "system/memory_recall": .hidden("It is about what Claude reads for itself."),
        "system/mirror_error": .hidden("Graftty keeps no second transcript."),
        "system/notification": .hidden("It is a short hint for the terminal."),
        "system/permission_denied": .hidden("The step's own result says so."),
        "system/plugin_install": .hidden("It happens before the conversation."),
        "system/session_state_changed": .hidden("The turn's start, requests and end say the same."),
        "system/task_progress": .hidden("The task already shows that it runs."),
        "system/thinking_tokens": .hidden("Claude keeps its thinking to itself."),
        "system/worker_shutting_down": .hidden("The connection reports its own end."),
    ]

    private static let sentByGraftty = Disposition.hidden("Only Graftty sends it.")

    static let controlRequests: [String: Disposition] = {
        let fromClaude: [String: Disposition] = [
            "can_use_tool": .shown,
            "elicitation": .notSupported,
            "hook_callback": .notSupported,
            "mcp_message": .notSupported,
            "request_user_dialog": .notSupported,
        ]
        let fromGraftty = [
            "apply_flag_settings", "background_tasks", "cancel_async_message", "file_suggestions", "get_binary_version",
            "get_context_usage", "get_hooks_listing", "get_session_cost", "get_settings", "get_task_output", "get_usage",
            "initialize", "interrupt", "list_models", "list_permission_rules", "mcp_call", "mcp_read_resource", "mcp_reconnect",
            "mcp_set_servers", "mcp_status", "mcp_toggle", "read_file", "register_repo_root", "reload_output_styles",
            "reload_plugins", "reload_skills", "rename_session", "rewind_files", "seed_read_state", "set_color",
            "set_has_subscribers", "set_max_thinking_tokens", "set_model", "set_permission_mode", "stop_task", "update_settings",
        ]
        return fromClaude.merging(fromGraftty.map { ($0, sentByGraftty) }) { first, _ in first }
    }()
}
