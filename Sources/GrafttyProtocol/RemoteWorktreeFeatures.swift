/// Capability advertisement sent by older Mobile builds' HTTP fallback.
/// Current Mobile builds use only the paired connection and never send it.
///
/// Older Mobile builds do not understand relayed route identifiers, so the
/// Mac only appends one-hop repositories and worktrees when this token is
/// present. SSH capability negotiation covers the paired-device transport;
/// this header provides the equivalent guard for HTTP polling.
public enum RemoteWorktreeFeatures {
    public static let headerName = "X-Graftty-Features"
    public static let oneHopRelay = "remote-worktrees-v1"
    /// The web client, which opens worktrees on every connected Mac and cloud agents.
    public static let webSidebar = "web-sidebar-v1"
}
