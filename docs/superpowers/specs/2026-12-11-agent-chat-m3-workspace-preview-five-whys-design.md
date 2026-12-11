# Agent Chat M3: Unified Per-Worktree Preview/Browser Split, Tabless Multi-Agent Map & Time Machine Five Whys

Date: 2026-12-11. Applies to: **Mac** (`Graftty`, `GrafttyCommandUI`, `GrafttyKit`, `GrafttyHostAgent`, `GrafttyRemoteClient`) and **GrafttyMobile** (`GrafttyMobileKit`, `GrafttyCommandUI`).
Builds on: M2 (`AGENT-6.247`–`AGENT-6.254`) and M1 (`AGENT-6.255`–`AGENT-6.261`).
Spec IDs reserved: **`AGENT-6.262`–`AGENT-6.270`**.

## Intent

Graftty is a native macOS and iOS app — not an 80×40 terminal. Today, Chat is an isolated text column, `graftty preview` opens a separate floating tray that covers the pane, Graftty Browser (`HostBrowserView` / `BrowserModeView` / `HeaderPortChips`) is a third separate surface, multiple agents in a worktree force tab-switching, and understanding *why* an agent made a choice requires polluting the main chat with follow-up tangents.

**Success:** on Mac, iPad, and iPhone:

1. **Unified Per-Worktree Preview + Browser:** Graftty Browser and `graftty preview` collapse into **one per-worktree Preview surface**. A worktree's Preview holds whatever agents or detected ports put in it — files/HTML/images/PDFs/Markdown (live-reloading on save) **and** live `http://localhost:<port>` / web URLs (rendered natively on Mac, or transparently tunneled over Graftty's existing SSH `LocalPortForward` / `BrowserProxy` on paired Mac, iPhone, and iPad). Content choice stays 100% up to the agents.
2. **Docked Integrated Split Workspace:** On wide Mac and iPad panes (≥ ~900pt), Chat sits on the left and the worktree's **Preview | Changes** pane docks seamlessly on the right (resizable, collapsible with one click, auto-opening when a preview or file changes appear, and never resetting when switching agents). On narrow Mac panes and iPhone, the split collapses cleanly to inline preview cards + a 1-tap Preview switcher.
3. **Tabless Multi-Agent Worktree:** Agents in a worktree do not need separate tabs in Chat. The architectural/preview view and Changes file list show **where each agent is working** (grounded in the files each agent actually touched, plus status/asking dots). Clicking an agent pin focuses that agent's conversation (dimming other agents' lines or switching focus cleanly without losing the shared right pane) and targets the composer to that agent. Off-stage agent approvals surface above the composer labeled with that agent's name. On narrow panes and iPhone, a compact agent-chip row appears **only when 2+ agents in the worktree are recently active**.
4. **Per-Turn "Five Whys" Time Machine Depth Stack (Pure Comprehension):** Every agent turn provides a quiet trigger (and clickable passages/bullets) to drill deeper into *why* using a **macOS Time Machine style receding Z-axis card stack + right-edge tick scrubber** (peeking parent headers on Mac/iPad, stacked card deck with swipe-back on iPhone). Five Whys is **strictly read-only comprehension** — it never sends messages to or mutates the main conversation. The same Time Machine scrubber lets the user fly back through saved revisions of a worktree's live preview/progress HTML to watch how the architecture and plan evolved.
5. **Plain UI language:** Never use the word `"steer"` anywhere in user-facing UI (use `Send now`, `Queue`, `Sent while working`, `Go deeper` / `Why?`).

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

- **Trigger on every agent turn (pure comprehension, never sends to main thread):**
  - Every completed agent turn exposes a quiet `"Go deeper"` / `"Why?"` affordance, and individual sections/bullets inside an agent reply are clickable/tappable to open the depth stack anchored on that exact passage.
- **Mac Time Machine Z-Axis Depth Stack (Mac, iPad, iPhone):**
  - Front card (`Z = 0`) displays the active depth level at 100% full width.
  - Parent levels (`Summary`, `Why 1`, `Why 2`, …) recede smoothly upward & slightly scaled down behind the front card with readable peeking title headers.
  - A **right-edge Time Machine tick scrubber** lets the user click, drag, or use `↑`/`↓`/`Esc` (or swipe down / tap peeking headers with subtle tick haptics on iPhone) to fly smoothly forward and backward through the stack.
- **Two-tier read-only evidence & explanation backend:**
  - **Tier 0 (instant, 0ms, 0 tokens):** First level surfaces local evidence already captured for that turn/claim (matching diff hunks, cited file lines, command output, reasoning summary).
  - **Tier 1 (recursive "Why?" side-channel):** Asking deeper runs an **isolated read-only** explanation query scoped to the selected passage + worktree context/evidence — never injecting messages into the main agent's turn or mutating conversation state.
  - **Explicitly non-steering:** No button in Five Whys sends a message to or modifies the main agent's thread.
- **Preview & Architecture Evolution Time Machine:**
  - Retain recent revision snapshots of a worktree's live-reloading preview HTML (in `FilePreviewHistory` / `RemotePreviewHistory`) and expose the same Time Machine receding stack + right-edge time scrubber so the user can fly back through earlier versions of `progress.html` or UI drafts to watch how the architecture and plan evolved.

## EARS `@spec` Requirements (TDD)

- **AGENT-6.262** When a worktree preview collection includes a live web or `localhost` URL alongside files, the application shall render both file previews and live web views inside the same per-worktree Preview surface, tunneling `localhost` URLs over the host SSH port-forwarding/proxy path for paired Mac and Mobile viewers.
- **AGENT-6.263** While Agent Chat is open in a pane at least 900pt wide on Mac or iPad and the worktree has a preview or file changes, the application shall dock the per-worktree Preview and Changes pane beside Chat without covering Chat with a floating tray, and shall collapse to single-column inline cards and a header switcher below 900pt and on iPhone.
- **AGENT-6.264** While multiple agents share a worktree in Chat, the application shall display each agent's live presence on the files and architectural components it is touching, keep the right-hand Preview/Changes pane stable when switching focused agents, and surface off-stage agent approvals above the composer named for the asking agent.
- **AGENT-6.265** On narrow panes and iPhone, the application shall show the compact multi-agent chip row above Chat only when two or more agents in the worktree are recently active, omitting it for single-agent or quiet worktrees.
- **AGENT-6.266** Every completed agent turn in Chat shall offer a read-only Five Whys drill-down trigger (and section-level tap/click targeting) that opens a Time Machine style receding depth stack with peeking parent headers and a right-edge scrubber without sending messages to or mutating the main conversation.
- **AGENT-6.267** When the user opens Five Whys on a turn or passage, Tier 0 shall surface locally retained backing evidence immediately, and deeper "Why?" requests shall execute in an isolated read-only side-channel without modifying the main agent's turn or context.
- **AGENT-6.268** While a worktree preview HTML updates across revisions, the application shall retain recent revision snapshots and let the user scrub backward and forward through them with the Time Machine stack to inspect how the architecture or design evolved.
- **AGENT-6.269** No user-facing label, button, tooltip, or accessibility string in Agent Chat shall use the word "steer".
- **AGENT-6.270** When an agent publishes a `localhost` URL via `graftty preview <url>` or the user activates a worktree port chip while in Chat, the URL shall open inside the worktree's unified Preview subject to the host's `browserTunnelAllowed` security policy.

## Verification Plan

1. RED/GREEN TDD for `AGENT-6.262`–`AGENT-6.270` across `GrafttyProtocolTests`, `GrafttyKitTests`, `GrafttyCommandUITests`, `GrafttyMobileKitTests`, `GrafttyRemoteClientTests`, and `GrafttyTests`.
2. Verify existing `BrowserTunnelAuthorizationTests` and `FilePreview*Tests` remain green (zero regressions to security hardening).
3. Verify Mac SwiftPM build/tests, iOS simulator build, `scripts/generate-specs.py --check`, and `scripts/check-linux-test-allowlist.py`.
4. Run `/code-review xhigh --fix` before opening the PR.
5. Maintain a live visual progress HTML via `graftty preview` showing both component progress and how the architecture/plan evolved.
