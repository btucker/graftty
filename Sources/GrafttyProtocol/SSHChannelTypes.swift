/// Wire-string identifiers for graftty's custom SSH channel types. These
/// strings are sent in `SSH_MSG_CHANNEL_OPEN` payloads and arrive on the
/// server side as `SSHChannelType.unknown(String)` per swift-nio-ssh.
///
/// The `@graftty.dev` suffix follows RFC 4254 §5.1's vendor-extension
/// convention; the channel types are namespaced and will not collide with
/// stock OpenSSH or other SSH libraries.
public enum SSHChannelTypeNames {
    /// Parent/worker replication control. Git pack streaming uses a separate data path.
    public static let mcpControl = "mcp-control-v1@graftty.dev"
    public static let mcpControlV2 = "mcp-control-v2@graftty.dev"

    public static let gitControl = "git-control-v1@graftty.dev"
    public static let gitControlV2 = "git-control-v2@graftty.dev"

    /// Duplex team discovery and messaging between authenticated Macs.
    public static let chromeTabs = "chrome-tabs-v1@graftty.dev"
    public static let chromeTabsV2 = "chrome-tabs-v2@graftty.dev"
    /// Duplex compressed ChromeTab channel with server-pushed binary JPEG frames.
    public static let chromeTabsV3 = "chrome-tabs-v3@graftty.dev"
    public static let team = "team@graftty.dev"
    public static let teamV2 = "team-v2@graftty.dev"

    /// Chat for one agent tab: a snapshot, then live updates, with the
    /// viewer's submissions and answers going the other way.
    public static let agentChat = "agent-chat-v1@graftty.dev"
    public static let agentChatV2 = "agent-chat-v2@graftty.dev"

    public static let terminalPaged = "terminal-paged-v1@graftty.dev"
    /// Paged terminal with streaming deflate output and binary-v2 compressed snapshots.
    public static let terminalPagedV2 = "terminal-paged-v2@graftty.dev"
    /// Single-RTT paged terminal attach with streaming deflate, visibility, and pause/resume.
    public static let terminalPagedV3 = "terminal-paged-v3@graftty.dev"
    /// Server-pushed snapshots of `[WorktreePanes]`. One channel per
    /// `RemoteHostConnection`.
    public static let panesState: String = "panes-state@graftty.dev"

    /// Origin-aware snapshots. Kept separate from the legacy channel so an
    /// older client can never mistake relayed aliases for local paths.
    public static let panesStateV2: String = "panes-state-v2@graftty.dev"

    /// Compressed origin-aware snapshots with lightweight resource updates and
    /// ping/pong liveness checks (avoiding 60s full-snapshot channel renewals).
    public static let panesStateV2Compressed: String = "panes-state-v2z@graftty.dev"

    /// Compressed hot-projected delta snapshots with revision-based reconnect
    /// resume, direct-peer relay exclusion, lightweight resource updates, and
    /// ping/pong keepalives.
    public static let panesStateV3: String = "panes-state-v3@graftty.dev"

    /// Client→server RPC for splittree mutations (`split`, `close`,
    /// `swap`). One channel per connection; RPCs serialised by the client.
    public static let paneControl: String = "pane-control@graftty.dev"

    /// Repository discovery and create/delete/acknowledge RPCs.
    public static let worktreeManagement: String = "worktree-management@graftty.dev"

    /// Compressed, request-ID multiplexed worktree-management channel.
    public static let worktreeManagementV2: String = "worktree-management-v2@graftty.dev"
}
