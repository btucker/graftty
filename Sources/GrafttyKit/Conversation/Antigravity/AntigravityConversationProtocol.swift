import Foundation
import GrafttyProtocol

/// What Chat does with each kind of step in the protocol of Antigravity 1.6.7.
enum AntigravityConversationProtocol {
    typealias Disposition = ClaudeStream.Disposition

    static let stepPrefix = "CORTEX_STEP_TYPE_"

    static let steps: [String: Disposition] = {
        let hidden = [
            "UNSPECIFIED": "It says nothing.",
            "DUMMY": "It is for Antigravity's own tests.",
            "CIDER_AGENT_DUMMY": "It is for Antigravity's own tests.",
            "FINISH": "The turn's end says the same.",
            "CHECKPOINT": "It is about Antigravity's own storage.",
            "CONFIG": "The settings say the same.",
            "CONVERSATION_HISTORY": "It is about what Antigravity reads for itself.",
            "DIRECTORY_RULES": "It is about what Antigravity reads for itself.",
            "EPHEMERAL_MESSAGE": "It is only for the model.",
            "KNOWLEDGE_ARTIFACTS": "It is about what Antigravity reads for itself.",
            "KNOWLEDGE_GENERATION": "It is about Antigravity's own storage.",
            "KI_INSERTION": "It is about what Antigravity reads for itself.",
            "MEMORY": "It is about what Antigravity reads for itself.",
            "RETRIEVE_MEMORY": "It is about what Antigravity reads for itself.",
            "BRAIN_UPDATE": "It is about Antigravity's own storage.",
            "SUGGESTED_RESPONSES": "Antigravity 1.6.7 never sent one.",
            "TASK_BOUNDARY": "The steps are shown themselves.",
            "CODE_ACKNOWLEDGEMENT": "The change itself is shown.",
            "TOOL_CALL_PROPOSAL": "The step that runs is shown.",
            "TOOL_CALL_CHOICE": "The step that runs is shown.",
            "TRAJECTORY_CHOICE": "The steps that were chosen are shown.",
        ].mapValues(Disposition.hidden)
        let shown = ["USER_INPUT", "PLANNER_RESPONSE", "ERROR_MESSAGE", "SYSTEM_MESSAGE", "GENERIC", "ASK_QUESTION"] + Array(tools.keys)
        return hidden.merging(shown.map { ($0, .shown) }) { hidden, _ in hidden }
    }()

    /// The name that a step has in the conversation, by its type.
    static let tools: [String: String] = [
        "RUN_COMMAND": "Command", "SHELL_EXEC": "Command", "SEND_COMMAND_INPUT": "Type into a command", "COMMAND_STATUS": "Check a command",
        "READ_TERMINAL": "Read the terminal", "WAIT": "Wait",
        "CODE_ACTION": "Edit", "FILE_CHANGE": "Edit", "PROPOSE_CODE": "Edit", "WRITE_BLOB": "Write", "MOVE": "Move", "DELETE_DIRECTORY": "Delete",
        "EDIT_NOTEBOOK": "Edit", "READ_NOTEBOOK": "Read", "EXECUTE_NOTEBOOK": "Run a notebook",
        "VIEW_FILE": "Read", "VIEW_FILE_OUTLINE": "Read", "VIEW_CODE_ITEM": "Read", "VIEW_CONTENT_CHUNK": "Read", "LIST_DIRECTORY": "List files",
        "FIND": "Find files", "GREP_SEARCH": "Search", "CODE_SEARCH": "Search", "INTERNAL_SEARCH": "Search", "MQUERY": "Search", "MOMA": "Search",
        "TRAJECTORY_SEARCH": "Search", "FIND_ALL_REFERENCES": "Find references", "TOOL_SEARCH": "Find a tool", "RETRIEVE_CONTENT": "Read",
        "SEARCH_WEB": "Web search", "READ_URL_CONTENT": "Read a page", "OPEN_BROWSER_URL": "Open a page",
        "MCP_TOOL": "Tool", "LIST_RESOURCES": "List resources", "READ_RESOURCE": "Read a resource", "RPC_ACTION": "Tool", "WORKSPACE_API": "Tool",
        "AGENCY_TOOL_CALL": "Tool", "RUN_EXTENSION_CODE": "Tool", "CLIPBOARD": "Clipboard", "GENERATE_IMAGE": "Create image",
        "NOTIFY_USER": "Notify", "INVOKE_SUBAGENT": "Agent", "BROWSER_SUBAGENT": "Agent", "GIT_COMMIT": "Commit", "POST_PR_REVIEW": "Review",
        "START_CODE_REVIEW": "Review", "PROPOSE_AI_COMMENTS": "Review", "CRITIQUE": "Review", "FINDINGS": "Review", "MANAGER_FEEDBACK": "Review",
        "PROPOSAL_FEEDBACK": "Review", "PLAN_INPUT": "Plan", "LINT_DIFF": "Check the code", "LINT_APPLET": "Check the code", "BUILD_CLEANER": "Build",
        "COMPILE": "Build", "COMPILE_APPLET": "Build", "BLAZE_BUILD_TARGETS": "Build", "BLAZE_TEST_TARGETS": "Test",
        "INSTALL_APPLET_DEPENDENCIES": "Install packages", "INSTALL_APPLET_PACKAGE": "Install packages", "RESTART_DEV_SERVER": "Restart the server",
        "SET_UP_FIREBASE": "Set up Firebase", "DEPLOY_FIREBASE": "Deploy to Firebase", "SET_UP_CLOUD_SQL": "Set up Cloud SQL",
        "CLOUD_SQL_UPDATE_SCHEMA": "Change a database", "CLOUD_SQL_EXECUTE_SQL": "Query a database",
        "EXECUTE_BROWSER_JAVASCRIPT": "Browser", "LIST_BROWSER_PAGES": "Browser", "CAPTURE_BROWSER_SCREENSHOT": "Browser", "CLICK_BROWSER_PIXEL": "Browser",
        "CAPTURE_BROWSER_CONSOLE_LOGS": "Browser", "READ_BROWSER_PAGE": "Browser", "BROWSER_GET_DOM": "Browser", "BROWSER_INPUT": "Browser",
        "BROWSER_MOVE_MOUSE": "Browser", "BROWSER_SELECT_OPTION": "Browser", "BROWSER_SCROLL_UP": "Browser", "BROWSER_SCROLL_DOWN": "Browser",
        "BROWSER_CLICK_ELEMENT": "Browser", "BROWSER_PRESS_KEY": "Browser", "BROWSER_SCROLL": "Browser", "BROWSER_RESIZE_WINDOW": "Browser",
        "BROWSER_DRAG_PIXEL_TO_PIXEL": "Browser", "BROWSER_MOUSE_WHEEL": "Browser", "BROWSER_MOUSE_UP": "Browser", "BROWSER_MOUSE_DOWN": "Browser",
        "BROWSER_LIST_NETWORK_REQUESTS": "Browser", "BROWSER_GET_NETWORK_REQUEST": "Browser", "BROWSER_REFRESH_PAGE": "Browser",
    ]

    /// A step has no type of its own until its tool starts.
    static let genericTools = [
        "run_command": "Command", "edit_file": "Edit", "write_file": "Write", "read_file": "Read", "search_web": "Web search", "invoke_subagent": "Agent",
    ]

    private static let presetPrefix = "AGENT_PERMISSION_PRESET_"

    static func mode(ofPreset preset: String) -> String {
        preset.replacingOccurrences(of: presetPrefix, with: "").lowercased().replacingOccurrences(of: "_", with: "-")
    }

    static let modes: [ConversationChoice] = [
        .init(id: "default", label: "Ask first"), .init(id: "request-review", label: "Request review"), .init(id: "vetted", label: "Vetted"),
        .init(id: "auto", label: "Auto"), .init(id: "turbo", label: "Turbo"), .init(id: "none", label: "None"),
    ]
}
