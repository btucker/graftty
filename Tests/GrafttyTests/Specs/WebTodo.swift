// Auto-generated inventory of unimplemented specs in this section.
// Promote a @Test(.disabled(...)) entry to a real @Test in a *Tests.swift
// file before implementing the behavior, then delete the entry from this
// inventory file. SPECS.md is regenerated from these markers by
// scripts/generate-specs.py.

import Testing

@Suite("WEB — pending specs")
struct WebTodo {
    @Test("""
@spec WEB-1.2: The application shall not bind to `0.0.0.0`.
""", .disabled("not yet implemented"))
    func web_1_2() async throws { }

    @Test("""
@spec WEB-2.1: While serving Web Access over Tailscale, the application shall resolve each incoming peer through Tailscale whois before serving content.
""", .disabled("not yet implemented"))
    func web_2_1() async throws { }

    @Test("""
@spec WEB-2.2: While serving Web Access over Tailscale, the application shall require the peer and the Mac to have the same Tailscale login.
""", .disabled("not yet implemented"))
    func web_2_2() async throws { }

    @Test("""
@spec WEB-2.3: When `whois` fails or the resolved LoginName differs, the application shall respond with HTTP `403 Forbidden`.
""", .disabled("not yet implemented"))
    func web_2_3() async throws { }

    @Test("""
@spec WEB-2.4: When Tailscale is unavailable, the application shall refuse to start a Tailscale listener.
""", .disabled("not yet implemented"))
    func web_2_4() async throws { }

    @Test("""
@spec WEB-3.4: WebSocket binary frames shall carry raw PTY bytes in both directions.
""", .disabled("not yet implemented"))
    func web_3_4() async throws { }

    @Test("""
@spec WEB-3.5: WebSocket text frames shall carry JSON control envelopes. Legacy `{"type":"resize","cols":<uint16>,"rows":<uint16>}` frames may update the PTY only for a socket that is already the confirmed display owner; ownership-aware clients shall use `hello`, `ownership`, `grid`, `takeControl`, and `ownerResize` envelopes from `WebControlEnvelope`, and a visible interactive `hello` shall acquire leadership on opening a worktree with no explicit controller. Clients may send `takeControl` from an explicit Take Control button or from an intentional terminal-input event, but preview attachments, focus, and resize events shall not claim ownership.
""", .disabled("not yet implemented"))
    func web_3_5() async throws { }

    @Test("""
@spec WEB-3.6: When the application responds to an HTTP request with `Connection: close`, it shall transmit exactly the number of body bytes declared in its `Content-Length` header to the client before closing the TCP connection, so clients never observe a truncated response (`ERR_CONTENT_LENGTH_MISMATCH`). This requirement applies even on links (e.g., Tailscale `utun`, MTU ~1280) whose kernel TCP send buffer cannot absorb the full response in a single non-blocking write.
""", .disabled("not yet implemented"))
    func web_3_6() async throws { }

    @Test("""
@spec WEB-4.1: When the user enables Web Access, the application shall start the selected listeners and report their status.
""", .disabled("not yet implemented"))
    func web_4_1() async throws { }

    @Test("""
@spec WEB-4.2: When the user disables web access, the application shall close all listening sockets and terminate all in-flight `zmx attach` children spawned for the web.
""", .disabled("not yet implemented"))
    func web_4_2() async throws { }


    @Test("""
@spec WEB-6.1: While serving Web Access, the application shall require HTTPS with a local address certificate or the Tailscale MagicDNS certificate.
""", .disabled("not yet implemented"))
    func web_6_1() async throws { }

    @Test("""
@spec WEB-6.2: The web client shall not forward terminal mouse events or OSC 52 clipboard sync.
""", .disabled("not yet implemented"))
    func web_6_2() async throws { }

    @Test("""
@spec WEB-7.2: When a client sends `POST /worktrees` with a JSON body `{repoPath, worktreeName, branchName}`, the application shall create a new worktree under `<repoPath>/.worktrees/<worktreeName>` on a fresh branch named `<branchName>`, starting from the repo's resolved default branch (same `GitOriginDefaultBranch` resolution the native sheet uses); discover the new worktree into `AppState.repos` so it appears in the sidebar immediately; spawn its first ghostty surface via the same `TerminalManager.createSurfaces` path the native sheet uses; and respond with `200` and `{sessionName, worktreePath}`. The `sessionName` is the `ZMX-2.1`-derived name of the first leaf, suitable for use as `/session/<sessionName>`.
""", .disabled("not yet implemented"))
    func web_7_2() async throws { }

    @Test("""
@spec WEB-7.4: When `git worktree add` fails (branch already exists, path already in use, fatal ref-format rejection, etc.), the application shall respond `409 Conflict` with the captured stderr as `{error: "<stderr>"}`. When post-git discovery or surface creation fails, the application shall respond `500 Internal Server Error` with the underlying message. The web-created worktree shall not leave the Mac's `AppState` holding a half-materialized entry: either the entry appears in `.running` state with a surface, or not at all.
""", .disabled("not yet implemented"))
    func web_7_4() async throws { }

    @Test("""
@spec WEB-7.5: The native Mac window's `selectedWorktreePath` shall not change as a side effect of a web-initiated `POST /worktrees`. Rationale: remote-creating a worktree from an iPad should not yank the local user's Mac window focus away from whatever they are currently doing. The new worktree still appears in the sidebar (via `WEB-7.2`'s discovery step) and a running pane is visible there.
""", .disabled("not yet implemented"))
    func web_7_5() async throws { }

    @Test("""
@spec WEB-8.1: When binding a Tailscale listener, the application shall use the MagicDNS hostname for all its links and refuse startup when the name is unavailable.
""", .disabled("not yet implemented"))
    func web_8_1() async throws { }

    @Test("""
@spec WEB-8.4: For `.magicDNSDisabled` and `.httpsCertsNotEnabled`, the Settings pane shall render a human-readable explanation plus a SwiftUI `Link` to the relevant Tailscale admin page (`https://login.tailscale.com/admin/dns`). For `.certFetchFailed`, it shall render the underlying message plus a note that Graftty retries automatically.
""", .disabled("not yet implemented"))
    func web_8_4() async throws { }

    @Test("""
@spec WEB-8.6: While the cert pair fetch is in flight on "Enable web access", the application shall hold a `.provisioningCert` status, render a `ProgressView` plus "Provisioning certificate from Tailscale…" message in the Settings pane, and shall not block the MainActor for the duration of the fetch. On completion the status shall transition to `.listening` (success), `.httpsCertsNotEnabled` (tailnet-disabled), or `.certFetchFailed(<message>)` (any other error) without leaving the pane stuck on `.provisioningCert`.
""", .disabled("not yet implemented"))
    func web_8_6() async throws { }

}
