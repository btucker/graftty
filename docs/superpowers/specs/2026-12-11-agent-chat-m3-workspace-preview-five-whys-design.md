# Agent Chat M3: Unified Per-Worktree Preview/Browser Split, Tabless Multi-Agent Map & Time Machine Five Whys

Date: 2026-12-11. Applies to: **Mac** (`Graftty`, `GrafttyCommandUI`, `GrafttyKit`, `GrafttyHostAgent`, `GrafttyRemoteClient`) and **GrafttyMobile** (`GrafttyMobileKit`, `GrafttyCommandUI`).
Builds on: M2 (`AGENT-6.247`–`AGENT-6.254`) and M1 (`AGENT-6.255`–`AGENT-6.261`).
Spec IDs reserved: **`AGENT-6.262`–`AGENT-6.270`**.

## Intent

Graftty is a native macOS and iOS app — not an 80×40 terminal. Today, Chat is an isolated text column, `graftty preview` opens a separate floating tray that covers the pane, Graftty Browser (`HostBrowserView` / `BrowserModeView` / `HeaderPortChips`) is a third separate surface, multiple agents in a worktree force tab-switching, and understanding *why* an agent made a choice requires polluting the main chat with follow-up tangents.

**Success:** on Mac, iPad, and iPhone:

1. **Unified Per-Worktree Preview + Browser:** Graftty Browser and `graftty preview` collapse into **one per-worktree Preview surface**. A worktree's Preview holds whatever agents or detected ports put in it — files/HTML/images/PDFs/Markdown (live-reloading on save) **and** live `http://localhost:<port>` / web URLs (rendered natively on Mac, or transparently tunneled over Graftty's existing SSH `LocalPortForward` / `BrowserProxy` on paired Mac, iPhone, and iPad). Content choice stays 100% up to the agents.
2. **Docked Integrated Split Workspace:** On wide Mac and iPad panes (≥ ~900pt), Chat sits on the left and the worktree's **Preview | Changes** pane docks seamlessly on the right (resizable, collapsible with one click, auto-opening when a preview or file changes appear, and never resetting when switching agents). Narrow Mac panes and iPhone use the existing worktree controls to open the panel.
3. **Tabless Multi-Agent Worktree:** Agents in a worktree do not need separate tabs in Chat. The architectural/preview view and Changes file list show **where each agent is working** (grounded in the files each agent actually touched, plus status/asking dots). Clicking an agent pin focuses that agent's conversation (dimming other agents' lines or switching focus cleanly without losing the shared right pane) and targets the composer to that agent. Off-stage agent approvals surface above the composer labeled with that agent's name. On narrow panes and iPhone, a compact agent-chip row appears **only when 2+ agents in the worktree are recently active**.
4. **Five Whys** opens from the context menu of a completed passage or activity. Each new level runs a skill in the selected agent’s session. The Time Machine stack keeps the answers separate from the visible chat transcript.
5. **Plain UI language:** Never use the word `"steer"` anywhere in user-facing UI (use `Send`, `Go deeper` or `Why?`).

## Scope & Architecture

### 1. Unified Per-Worktree Preview + Live Browser (`Sources/GrafttyProtocol/`, `Sources/Graftty/Views/`, `Sources/GrafttyMobileKit/UI/`, `Sources/GrafttyRemoteClient/`)

- Introduce a unified `WorktreePreviewItem` model (extending existing `FilePreviewHistory` / `RemotePreviewHistory`) supporting two content kinds within the same per-worktree collection:
  - `.file(FilePreviewFile)` — existing `graftty preview` HTML, Markdown, image, PDF, and Quick Look files with live reload on save.
  - `.web(url: URL, title: String?, portBinding: PortBinding?)` — a live web / `localhost:<port>` view.
- **Live localhost loading across Mac & Mobile:**
  - On local Mac: renders directly in an embedded `WKWebView` (with Back / Forward / Reload / Open in default browser controls).
  - On paired Mac, iPhone, and iPad: reuses Graftty's existing SSH port-forwarding stack (`LocalPortForward` / `BrowserProxy` / `HostBrowserView` + `SSHHostSessionConfiguration.browserTunnelAllowed`) so `http://localhost:<port>` loads transparently inside the same per-worktree Preview pane without a separate browser sheet! Keep remote Chrome-tab mode (`ChromeTabViewer`) available as an optional toggle when host cookies/auth are needed.
- Clicking a `HeaderPortChips` localhost chip (or running `graftty preview http://localhost:<port>`) opens/adds that live URL right inside the worktree's unified Preview.
- Agents remain completely free to publish whatever (if anything) they want to Preview.

### 2. Docked Chat + Worktree Preview / Changes Split (`Sources/Graftty/Views/WorkspaceContentView.swift`, `RemoteWorkspaceContentView.swift`, `Sources/GrafttyCommandUI/AgentChat/`, `Sources/GrafttyMobileKit/`)

- **Wide Mac & iPad panes (width ≥ 900pt):**
  - Resizable horizontal split: steerable Chat on the left (~40–45%), worktree-scoped right pane (~55–60%) with tabs for **Preview** (the unified per-worktree `FilePreviewTray` in frameless `isWindowed` mode + live web preview) and **Changes** (unified syntax-colored git/turn diff with line numbers and click-to-quote into the composer).
  - When Chat is open with the docked split active, new `graftty preview` publications update the docked right pane in place instead of spawning an overlapping floating tray over Chat.
  - One-click toolbar toggle (`Split Preview`) collapses/expands the right pane and persists per device; stays collapsed automatically when a worktree has no previews and no diff yet so pure Q&A stays clean.
- **Narrow Mac panes (< 900pt) & GrafttyMobile (iPhone):**
  - Automatically collapses to single-column Chat with compact inline preview/diff cards and a 1-tap `Preview` button in the header opening the full-screen per-worktree Preview pager.

### 3. Tabless Multi-Agent Presence on Architecture & Changes (`Sources/GrafttyCommandUI/`, `Sources/Graftty/`, `Sources/GrafttyMobileKit/`)

- **Single Chat surface per worktree (no per-agent tab strip required in Chat):**
  - Derive each agent's live location from files it recently read/edited (`AgentChatItem.kind == .fileChange / .tool`) and active status/asks.
  - Show quiet muted agent badges (letter/name + status dot: pulsing blue while working, amber while asking, dimmed when recently finished — matching `2026-11-23-multi-agent-gallery-design.md` restraint) directly on the matching **Changes** file headers and overlaid/linked on architectural preview components (supporting optional `data-agent-id` / `data-path` attributes in HTML progress previews, falling back honestly to an unattached pin if a file isn't mapped to a box).
  - Clicking an agent pin focuses that agent's conversation in the left Chat pane (or filters/dims other agents' rows in a unified view) and sets the composer target to that agent with an honest delivery hint (`Send now` vs `Queues until safe point`), without resetting the right-hand Preview/Changes pane.
  - Off-stage agent approvals/asks surface above the composer labeled with that agent's name so the user can approve in one click without switching views.
- **Narrow panes & iPhone:** Show a compact agent-chip row above Chat **only when 2+ agents in the worktree are recently active** (working, asking, or active within the recent window, e.g., 15 minutes); hide it completely for single-agent or quiet worktrees.

### 4. Per-Turn "Five Whys" Time Machine Depth Stack (`Sources/GrafttyCommandUI/AgentChat/`, `Sources/GrafttyKit/AgentChat/`)

- Hold or secondary-click a completed passage or activity for **Select** and **Why?**. The existing worktree controls open Preview and Changes. Chat and Terminal have no extra preview bar at the bottom.
- The first question opens a sheet with the original passage behind the loading card. Earlier levels recede behind the active card. Use the tick rail, parent headers or horizontal swipes to revisit levels without calling the agent again.
- Each new level requests one cause from the live session. This supersedes the original isolated-query proposal. The request is a real provider turn and remains in Terminal history. Chat filters the generated turn from the ordinary conversation.
- The host creates a private request. The graftty-why skill reads the quoted passage, retained evidence and earlier answers via `graftty why show`. It explains the latest cause and returns one level via `graftty why answer --stdin`. The skill asks for evidence and instructs the agent to leave project files alone.
- The requesting viewer caches the path by conversation, reply, passage and evidence. Failure leaves the previous levels intact and offers a retry.
- **Preview & Architecture Evolution Time Machine:**
  - Retain recent revision snapshots of a worktree's live-reloading preview HTML (in `FilePreviewHistory` / `RemotePreviewHistory`) and expose the same Time Machine receding stack + right-edge time scrubber so the user can fly back through earlier versions of `progress.html` or UI drafts to watch how the architecture and plan evolved.

## EARS `@spec` Requirements (TDD)

- **AGENT-6.262** When a worktree preview collection includes a live web or `localhost` URL alongside files, the application shall render both file previews and live web views inside the same per-worktree Preview surface, tunneling `localhost` URLs over the host SSH port-forwarding/proxy path for paired Mac and Mobile viewers.
- **AGENT-6.263** While Agent Chat is open in a pane at least 900pt wide on Mac or iPad and the worktree has a preview or file changes, the application shall dock the per-worktree Preview and Changes pane beside Chat without covering Chat with a floating tray, and shall use the header controls to open the panel below 900pt and on iPhone.
- **AGENT-6.264** While multiple agents share a worktree in Chat, the application shall display each agent's live presence on the files and architectural components it is touching, keep the right-hand Preview/Changes pane stable when switching focused agents, and surface off-stage agent approvals above the composer named for the asking agent.
- **AGENT-6.265** On narrow panes and iPhone, the application shall show the compact multi-agent chip row above Chat only when two or more agents in the worktree are recently active, omitting it for single-agent or quiet worktrees.
- **AGENT-6.266** When the user holds or secondary-clicks a completed passage, the application shall offer Select and Why in a menu and show explanations in a navigable Time Machine stack without persistent transcript buttons.
- **AGENT-6.267** When the user asks for a new depth, the application shall show loading progress, request one explanation from the bound session through the Why skill and CLI, and reuse completed levels when navigating or reopening.
- **AGENT-6.268** While a worktree preview HTML updates across revisions, the application shall retain recent revision snapshots and let the user scrub backward and forward through them with the Time Machine stack to inspect how the architecture or design evolved.
- **AGENT-6.269** No user-facing label, button, tooltip, or accessibility string in Agent Chat shall use the word "steer".
- **AGENT-6.270** When an agent publishes a `localhost` URL via `graftty preview <url>` or the user activates a worktree port chip while in Chat, the URL shall open inside the worktree's unified Preview subject to the host's `browserTunnelAllowed` security policy.

## Verification Plan

1. RED/GREEN TDD for `AGENT-6.262`–`AGENT-6.270` across `GrafttyProtocolTests`, `GrafttyKitTests`, `GrafttyCommandUITests`, `GrafttyMobileKitTests`, `GrafttyRemoteClientTests`, and `GrafttyTests`.
2. Verify existing `BrowserTunnelAuthorizationTests` and `FilePreview*Tests` remain green (zero regressions to security hardening).
3. Verify Mac SwiftPM build/tests, iOS simulator build, `scripts/generate-specs.py --check`, and `scripts/check-linux-test-allowlist.py`.
4. Run `/code-review xhigh --fix` before opening the PR.
5. Maintain a live visual progress HTML via `graftty preview` showing both component progress and how the architecture/plan evolved.
