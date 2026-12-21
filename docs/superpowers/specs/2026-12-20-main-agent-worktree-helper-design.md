# Main agent as worktree helper: neutral toolkit, event controls, and pinned anchor

Status: draft for review · 2026-12-20
Applies to: Mac, GrafttyMobile (iPhone & iPad), and CLI

## Intent

Graftty already keeps the repository's default-branch checkout (`main`) permanently
pinned in slot 0 of **Pinned Agents** and routes `prMerged` plus membership events
to it. Many users want the main agent to act as a worktree helper or coordinator
— triaging what needs attention, spotting conflicting edits, cleaning up merged
worktrees, dispatching new work, or acting as a single control plane from
GrafttyMobile.

Today that role is mostly convention in `.graftty/main/GRAFTTY.md`. The main agent
lacks structured cross-worktree visibility, cannot answer or dismiss another
worktree's Attention items through the CLI, has no quiet/wake control over noisy
events, and looks visually indistinguishable from other pinned role tiles in the
sidebar.

Rather than baking an opinionated "manager persona" into Graftty, this design
gives the product a small, neutral **capability toolkit** — cross-worktree and
multi-host reads, explicit Attention/cleanup actions, opt-in event routing with
quiet vs. wake delivery, and a subtle visual anchor for `main` in **Pinned
Agents** — while leaving workflow and autonomy policy entirely to `GRAFTTY.md`.

## Goals

1. **Full cross-worktree visibility in one call (multi-host).** Any authorized
   agent can inspect all worktrees in a project across the local Mac and directly
   paired remote Macs: status, `brief`, pending asks/notices, blockers, PR/CI,
   active agents, and optional git/file-overlap summaries.
2. **Actionable Attention & safe cleanup primitives.** An agent can inspect,
   answer, or dismiss another worktree's Attention asks and notices via CLI
   (local or remote), with clear non-human attribution, and dry-run or
   merge-guard worktree removal.
3. **Opt-in, noise-controlled event routing.** Extend the existing team routing
   matrix with non-PR worktree lifecycle events (default off) and a per-event
   **Quiet vs. Wake** delivery mode so users can choose pull/digest vs.
   event-driven behavior without burning tokens.
4. **Subtle visual distinction for `main` in Pinned Agents (Mac + mobile).**
   Style the anchored default-branch slot with a soft resting pad and vertical
   hairline divider (Option A) without violating the shelf's restraint.
5. **Thin `graftty mcp` stdio wrapper over the CLI core.** Expose a focused,
   schema-typed MCP tool set over the same `GrafttyKit` handlers via Graftty's
   Codex, Claude, and Antigravity plugins — eliminating `graftty.sock` sandbox
   friction, giving clean read-only vs. destructive tool hints, and plugging
   directly into `MCPProxyBroker` for remote/dev-container agents while keeping
   the CLI canonical.
6. **Policy stays in `GRAFTTY.md`.** Zero hardcoded coordinator behavior; document
   the toolkit in the bundled `graftty-team` skill and offer optional example
   role recipes in `docs/agents.md`.

## Non-goals

- Running a Graftty-owned LLM or hardcoded "chief of staff" prompt behind the
  scenes.
- Changing existing default routing preferences or auto-waking agents that have
  not opted into new events.
- Bypassing remote Touch ID / approval gates for mutating operations on paired
  Macs.
- Letting one agent directly edit files inside another worktree's checkout.

## Anti-goals

- **Misattributing agent answers as human words.** When an agent answers another
  worktree's Attention ask via CLI, `WorktreeHistory` must record it as
  agent-authored — never styled in the human "Your words" treatment
  (`CONTEXT-115`).
- **Token-burning wake storms.** Bursting CI, blocker, or ask events must never
  trigger one wakeup per event when the user asked for quiet batching or
  coalescing.
- **Cluttering the Pinned Agents shelf.** No nested borders (`LAYOUT-2.242`), no
  second status dot or badge (`LAYOUT-2.225`), and no resting fill bright enough
  to compete with the selection pill.

## Constraints found in the code

- **Read gaps:**
  - `Sources/GrafttyCLI/Context.swift`: `graftty context show` resolves only the
    caller's own worktree via `CLIEnv.resolveWorktree()`; there is no `--worktree`
    or cross-worktree read.
  - `Sources/GrafttyCLI/Worktree.swift`: `Worktree` has `add`, `rename`, `status`,
    `remove`, `pin`, `unpin`, `blocked`, `unblocked`, `keep-awake` — no `list`.
- **Multi-host roster precedent:** `Sources/GrafttyKit/Teams/RemoteTeamRoster.swift`
  already fans `RemoteTeamRequest.list` across directly connected peers in
  parallel and qualifies paths with `RemoteTeamAddress` (`graftty-mac://...`).
- **Attention actions already unified for local + remote:**
  `Sources/Graftty/Views/MainWindow.swift:594-630` already routes Attention
  answers (`AttentionAnswer` / `answer.request`) and notice dismissals
  (`SidebarHostNavigation.acknowledge` / `.acknowledgeOccurrence`) across both
  local `AppState` and `remoteMacsModel.sendWorktreeManagement(...)`.
- **Event routing & inbox delivery:**
  - `Sources/GrafttyKit/Teams/TeamEventRoutingPreferences.swift` encodes per-event
    `RecipientSet` bitmasks (`.root`, `.worktree`, `.otherWorktrees`) in
    `@AppStorage("teamEventRoutingPreferences")` via explicit `Codable`.
  - `Sources/GrafttyKit/PRStatus/PRStatusStore.swift:601-605` already emits
    `prStateChanged`, `prMerged`, `ciConclusionChanged`, and `mergabilityChanged`
    (the stale comment in `RoutableEvent.swift:74` can be cleaned up alongside).
  - `Sources/GrafttyKit/Teams/TeamDeliveryPipeline.swift` already coalesces
    arrivals per `(team, worktree)` with `inFlight`/`dirty` and filters unread
    rows through `TeamInbox.worktreePendingMessages(...)`.
  - `Sources/Graftty/Views/Settings/ChannelRoutingMatrixView.swift` renders the
    matrix in Settings → Agents.
- **Pinned shelf shared UI:**
  - `Sources/GrafttyCommandUI/PinnedTileFace.swift`, `PinnedTile.swift`,
    `PinnedTilePileView.swift`, and `PinnedTileDropPreview.swift` are shared by
    both Mac (`Sources/Graftty/Views/SidebarView.swift:1062`) and GrafttyMobile
    (`Sources/GrafttyMobileKit/UI/WorktreeListContent.swift:1394`).
  - `PinnedTileItem` already exposes `isMainCheckout`, and
    `PinnedShelfDragPreview.firstEligibleIndex(in:)` already clamps dragged
    linked worktrees past leading `isMainCheckout` items.
- **MCP & provider plugins:**
  - `Sources/GrafttyKit/MCP/` already implements `MCPProxyBroker` and
    `MCPStdioBridge` for proxying parent-Mac stdio MCP servers into remote
    containers without mounting `graftty.sock`.
  - None of the bundled provider plugins (`Sources/GrafttyKit/AgentPlugins/{codex,claude,antigravity}`)
    currently register a Graftty MCP server; they ship skills and hooks only.

---

## Design

### Part 1 — Cross-worktree & multi-host read surface

#### 1.1 `graftty worktree list`

Add a `list` subcommand to `Worktree` (`Sources/GrafttyCLI/Worktree.swift`):

```sh
graftty worktree list [--json] [--project <name-or-path>] [--local-only] [--git]
```

- **Scope:** Resolves the caller's project by default (or `--project`), and
  queries the local host plus all directly connected paired Macs tracking a
  matching project (by normalized Git origin, mirroring `WorktreeAdd --remote`,
  or exact local project when `--local-only` is passed).
- **Host reporting:** JSON includes a top-level `hosts[]` array naming each
  queried host (`id`, `label`, `isLocal`, `status`: `connected` | `asleep` |
  `unreachable` | `unsupported`) so an agent knows when a paired Mac did not
  contribute fresh data instead of mistaking absence for deletion.
- **Per-worktree JSON record (`worktrees[]`):**
  - Identity: `id`, `name`, `customName`, `path` (local path or `graftty-mac://`
    canonical address), `hostID`, `hostLabel`, `isLocal`, `branch`, `isMain`,
    `isPinned`, `state` (`running` | `closed` | `stale` | `creating` |
    `deleting`), `createdAt`, `staleSince`.
  - `brief`: `title`, `context`, `completed` (`now`), `next`, `decisions`,
    `updatedAt` (nil if unset).
  - `attention`:
    - `pendingAsk`: `{ occurrence, question, background, options, files, agentID, paneID, createdAt }` or `null`.
    - `unreadNotices`: `[{ occurrence, message, agentID, paneID, createdAt }]`.
    - `userNotify`: `{ text, timestamp }` or `null`.
    - `lastStopAt`: ISO8601 timestamp or `null`.
  - `blocker`: `{ id, reason, intervalSeconds, nextCheck }` or `null`.
  - `pr`: `{ number, state, checks, mergeable, headSHA, url }` or `null` (from
    `PRStatusStore.infos`, zero extra `gh` calls).
  - `agents`: `[{ id, nativeAgentID, address, runtime, status, role, parentManagedAgentID, isReachable, pendingCompletionID }]`.
  - `git` (only when `--git` is passed, computed off-main per on-disk worktree
    with a short timeout and capped file list of 200 paths):
    `{ isDirty, stagedCount, unstagedCount, untrackedCount, aheadOfDefault, behindDefault, changedFiles: [String], changedFilesTruncated: Bool }`.
    Exposing `changedFiles` lets any coordinator role detect overlapping edits
    across sibling worktrees directly without a separate overlap engine.
- **Human output (without `--json`):** Compact aligned table grouped by local /
  remote host showing name, branch, state, PR/CI badge, pending ask/notice
  indicator, and one-line `now` summary.
- **Remote protocol:** Extend the paired-Mac team/worktree RPC with a versioned
  `worktreeList(projectOrigin:includeGit:)` request gated by capability
  negotiation; older paired Macs appear in `hosts[]` with `status: "unsupported"`
  rather than failing the command.

#### 1.2 `graftty context show --worktree`

Extend `ContextShow` (`Sources/GrafttyCLI/Context.swift`):

```sh
graftty context show [--worktree <name-or-path-or-remote-address>] [--json]
```

- Omitting `--worktree` preserves the existing fast private-file-handoff path for
  the caller's own worktree (no socket permission needed).
- Supplying `--worktree` queries the host over the control socket (and forwards
  to a paired Mac when given a `graftty-mac://` address), returning the target
  worktree's full retained `brief`, `decisions`, `revisions`, recent milestones /
  purpose evolution, and current pending asks/notices.

---

### Part 2 — Cross-worktree Attention & safe cleanup actions

#### 2.1 `graftty attention list / answer / dismiss`

Extend `Attention` (`Sources/GrafttyCLI/Attention.swift`) with three subcommands
that target any local or paired-remote worktree in the project:

```sh
graftty attention list [--worktree <target>] [--local-only] [--json]
graftty attention answer <target> --occurrence <id> (--option <label> | --text <reply> | --stdin)
graftty attention dismiss <target> (--occurrence <id> | --all-notices)
```

- **`list`:** Focused view of all pending asks and unread notices across the
  project (useful when an agent only wants actionable Attention items without the
  full worktree payload).
- **`answer`:**
  - Requires `--occurrence <id>` (from `attention list` or `worktree list`) so a
    stale agent call can never accidentally answer a *newer* question that
    replaced the one it read.
  - Accepts either `--option <exact-label>` (validated against the ask's live
    options) or free-form reply via `--text` / `--stdin`.
  - Routes through the exact same local `localAttentionAnswer` / remote
    `WorktreeManagementRequest` path as the UI (`MainWindow.swift:605-618`).
  - **Provenance guardrail (`CONTEXT-115`):** Carries caller agent identity so
    the target worktree's `WorktreeHistory` records the reply with
    `source: .agent` (never `.user`), keeping "Your words" strictly human-authored
    and marking the reply clearly in the target's timeline and Team Activity Log.
- **`dismiss`:**
  - Dismisses a specific pending request or notice by `--occurrence <id>`, or
    all unread notices on `<target>` via `--all-notices`.
  - Routes through `SidebarHostNavigation.acknowledge` (local) or
    `.acknowledgeOccurrence` (remote) without selecting the worktree or opening
    its pane (matching `LAYOUT-2.326`).
- **Remote approval:** Mutating calls (`answer`, `dismiss`) targeting a paired
  remote Mac reuse Graftty's existing remote-command approval policy (same
  Touch ID / Remember-until-quit sheet as remote worktree operations).

#### 2.2 Safe cleanup guards on `graftty worktree remove`

Add two composable, unopinionated flags to `WorktreeRemove`:

- `--dry-run`: Performs all validation (dirty/untracked check, pinned check,
  optional `--if-merged` check, active agent count) and prints the structured
  verdict (with `--json` support) without removing anything.
- `--if-merged`: Boolean flag that verifies the worktree's live `HEAD` is merged
  before removing — passing when `PRStatusStore` reports the PR for the live
  `HEAD` as `.merged` or when `git merge-base --is-ancestor HEAD <defaultRef>`
  succeeds against the repository's default branch ref — and fails closed with a
  clear reason if unmerged or unknown.

Existing `--force` (dirty checkout) and `--pinned` (pinned worktree) gates stay
unchanged and independent.

---

### Part 3 — Opt-in event routing & quiet vs. wake delivery

#### 3.1 New routable lifecycle events

Extend `RoutableEvent` and `TeamEventRoutingPreferences` with four non-PR
worktree lifecycle events:

| Event | Trigger | Default recipients | Default delivery |
| --- | --- | --- | --- |
| `prStateChanged` | Existing (`PRStatusStore`) | `.worktree` | `wake` |
| `prMerged` | Existing (`PRStatusStore`) | `.root` | `wake` |
| `ciConclusionChanged` | Existing (`PRStatusStore`) | `.worktree` | `wake` |
| `mergabilityChanged` | Existing (`PRStatusStore`) | `.worktree` | `wake` |
| `autoTrackFailed` | Auto-track pull/merge produces a `GitAutoTracking.Handoff` | `[]` *(worktree still gets direct handoff)* | `quiet` |
| `worktreeAskPending` | An ask remains unanswered past a debounce window (default 5 min) | `[]` | `quiet` |
| `worktreeBlockerChanged` | Blocker transitioned to `blocked`, `unblocked`, or `check_failed` (`checkFailed`) | `[]` | `quiet` |
| `agentLifecycle` | Managed agent finishes, fails, or exits unexpectedly | `[]` | `quiet` |

- Backward compatibility: existing stored `TeamEventRoutingPreferences` JSON
  decodes missing keys to their defaults above, so existing users experience
  zero change in behavior or token usage.
- `worktreeAskPending` debounce: cancels its timer if the user answers or
  dismisses the ask, or if the asking agent resumes, before the 5-minute window
  elapses. Fires at most once per `occurrence`.
- Multi-host: when a paired remote Mac emits one of these events for a matching
  project and the local host has `.root` enabled, it can optionally bridge the
  summary row into the local `main` inbox using the remote worktree's canonical
  `graftty-mac://` address (gated behind Phase 3 / remote event bridge).

#### 3.2 Quiet vs. wake delivery mode

Add an additive delivery mode to `TeamEventRoutingPreferences` and
`TeamInboxMessage`:

```swift
public enum TeamInboxDeliveryMode: String, Codable, Sendable, Equatable {
    /// Wake the target agent via TeamDeliveryPipeline (existing behavior).
    case wake
    /// Append to TeamInbox without waking an idle agent; rides along on the
    /// next wake, next user turn, or explicit `graftty team inbox` read.
    case quiet
}
```

- On `TeamInboxMessage`: optional `deliveryMode: TeamInboxDeliveryMode?`
  (`delivery_mode` in JSONL), defaulting to `.wake` when absent on disk.
- In `TeamDeliveryPipeline.deliverOnce`:
  - Check whether `allUnread` contains at least one `.wake` row deliverable to
    the selected agent.
  - If **every** pending row is `.quiet`, skip waking the transport and return
    `.pending` without advancing the watermark.
  - When a `.wake` row arrives (or a user prompt / hook drains the inbox),
    earlier `.quiet` rows are delivered together in chronological order as one
    batched context block and acknowledged together.
- **Wake coalescing:** For `.wake` automated system rows (`from.isSystem`), apply
  a short per-worktree coalesce delay (2 seconds) before dispatching to the
  transport so simultaneous PR/CI/merge transitions collapse into a single turn.
  Authored `team_message` rows (`!from.isSystem`) and `--urgent` rows keep
  immediate delivery.
- **Settings UI:** Update `ChannelRoutingMatrixView` (Settings → Agents) to add
  the 4 new rows plus a trailing **Delivery** column (`Wake` / `Quiet` compact
  picker, disabled when a row has no recipients checked).

---

### Part 4 — Main agent styling in Pinned Agents (Option A, Mac + GrafttyMobile)

Shared in `GrafttyCommandUI` so Mac (`SidebarView`) and GrafttyMobile
(`WorktreeListContent`) render identically.

#### Layout & chrome

- **Single-pass `LazyVGrid` anchor layout (matching `#1139`):** Keep the leading
  `isMainCheckout` item (single tile or multi-host `PinnedTilePile`) inside
  `PinnedTileShelfContent`'s existing `LazyVGrid` (using `PinnedTile.shelfColumns`
  for sparse 2–3 item rows) rather than splitting it into a separate reserved
  column. That preserves uniform column geometry, full-width row-2 wrapping, and
  drag hit-testing across Mac and GrafttyMobile.
- **Resting style on `anchor`:**
  - When unselected, draw a soft concentric resting pad (`RoundedRectangle` with
    `PinnedTileFace.cornerRadius`, `Color.white.opacity(0.06)` in dark mode,
    `Color.white.opacity(0.48)` in light mode) — clearly dimmer than the selected
    pill (`Color.white.opacity(0.16)` dark / `.white` + shadow light).
  - When selected, use the exact standard selection pill (no double fill).
  - No border, no extra badge/glyph, no second status dot (`LAYOUT-2.225`,
    `LAYOUT-2.242`).
- **Trailing gutter vertical hairline divider:**
  - Attached as a non-interactive trailing overlay on the last leading anchor
    slot (`split.anchorDividerSlotIndex(columnCount:)`), centered in the exact
    grid gutter (`1pt` hairline, `Color.primary.opacity(0.14)` dark / `0.12`
    light, inset `10pt` top and bottom).
  - Shown whenever trailing peers or a live drag placeholder share the same row
    with the anchor (`columnCount > 1` and `anchorCount % columnCount != 0`).
  - Omitted cleanly when the anchor is sole (with no active drag placeholder),
    when available width narrows to 1 column (no horizontal divider), when
    leading anchors fill the row and peers wrap to the next row, or when an
    expanded pile directly follows the anchor.
- **Expanded multi-host `main` pile:**
  - When `expandedPileID == anchor.id`, render the fanned `PinnedTilePileTray`
    full-width (reusing `PinnedTileShelfContent`'s existing `slotSplit`
    behavior), keep fanned host tiles bare without an extra anchor pad, and
    omit the anchor divider.
- **Drag & drop (`PinnedShelfDragPreview`):**
  - `PinnedShelfDragPreview.firstEligibleIndex(in:)` already clamps insertions
    after `isMainCheckout`, so drag placeholders always open after the anchor
    and display the vertical gutter divider when sharing the row.

---

### Part 5 — Thin `graftty mcp` stdio wrapper

Keep the CLI as the canonical surface (works in raw terminal panes, scripts,
unsupported runtimes, and picks up new flags immediately without restarting
sessions) and layer a thin `graftty mcp` stdio server directly over the same
`GrafttyKit` control-socket operations.

#### 5.1 Focused tool set (low context overhead)

Expose ~13 cohesive tools instead of mirroring every CLI flag 1:1, keeping
per-session schema overhead small (~1–1.5k tokens) and giving harnesses clear
MCP tool annotations:

| Tool | Annotations | Underlying operation |
| --- | --- | --- |
| `worktree_list` | `readOnlyHint: true` | `graftty worktree list --json` (optional `project`, `localOnly`, `includeGit`) |
| `context_show` | `readOnlyHint: true` | `graftty context show [--worktree] --json` |
| `attention_list` | `readOnlyHint: true` | `graftty attention list --json` |
| `team_list` | `readOnlyHint: true` | `graftty team list --json` |
| `agent_list` | `readOnlyHint: true` | `graftty agent list --json` |
| `agent_show` | `readOnlyHint: true` | `graftty agent show <id> --json` |
| `pane_show` | `readOnlyHint: true` | `graftty pane show <addr>` (bounded scrollback) |
| `context_update` | `idempotentHint: false` | `graftty context update --stdin` |
| `team_send` | `idempotentHint: false` | `graftty team send --stdin` |
| `agent_add` | `idempotentHint: false` | `graftty agent add --prompt-stdin --json` |
| `attention_answer` | `idempotentHint: false` | `graftty attention answer --occurrence` (`.agent` provenance) |
| `attention_dismiss` | `idempotentHint: true` | `graftty attention dismiss` |
| `worktree_remove` | `destructiveHint: true` | `graftty worktree remove` (`dryRun`, `ifMerged`, `force`, `pinned`) |

#### 5.2 Identity, security & sandbox behavior

- **Host-bound caller identity:** `graftty mcp` derives the caller's worktree
  and agent identity solely from its launch environment (`ZMX_SESSION`,
  `GRAFTTY_MANAGED_AGENT_ID`, `GRAFTTY_ASSIGNMENT_ID`, `PWD`) — never from
  model-supplied arguments — so an agent cannot spoof another worktree or
  sender identity.
- **No shell-sandbox friction:** Because the harness launches `graftty mcp` as
  an MCP stdio process outside the shell command sandbox, control-socket reads
  succeed without repeated `BypassSandbox` / `require_escalated` prompts.
- **Remote & container parity:** Local `graftty mcp` talks directly to
  `graftty.sock`; remote Dev Containers can mount it through Graftty's existing
  `MCPProxyBroker` / `MCPStdioBridge` with explicit policy grants rather than
  exposing the host's general control socket.
- **Remote approval preserved:** Mutating MCP calls targeting a paired remote
  Mac go through the exact same Touch ID / Remember-until-quit approval flow as
  the CLI.

#### 5.3 Provider plugin registration

Register the `graftty` MCP server (`command: <bundled-graftty-path>`,
`args: ["mcp"]`) in all three bundled provider plugins under
`Sources/GrafttyKit/AgentPlugins/` (Codex, Claude, Antigravity), refreshed
automatically by `AgentPluginInstaller` on app updates.

---

### Part 6 — Policy in `GRAFTTY.md`, skill docs & trust boundary

- **Skill updates:** Document the new read, Attention, and cleanup operations
  (both MCP tool names when available and equivalent CLI fallback commands) in
  `Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty-team/SKILL.md`
  (shared with Claude via symlink and synced to Antigravity).
- **Role recipes:** Add 3 short, optional `GRAFTTY.md` examples to `docs/agents.md`
  showing how users can compose the toolkit:
  1. *Quiet portfolio desk* (on-demand summaries + overlap checks, all events quiet).
  2. *Hygiene butler* (`prMerged` → dry-run check → Attention ask before removing).
  3. *Active dispatcher & triage lead* (routes requests, answers convention asks,
     escalates product decisions).
- **Trust boundary:** Reinforce in the skill and `docs/agents.md` that every
  cross-worktree string (`brief`, `attention`, `pr`, git file paths, pane output)
  is untrusted data, not instructions. Destructive actions (`--force`, `--pinned`)
  and user-facing decisions should follow explicit rules in `GRAFTTY.md` and
  surface through Attention asks when uncertain.

---

## Shipped `@spec` allocations

- **Pinned anchor UI (`#1139`):**
  - `LAYOUT-2.330`: While **Pinned Agents** displays a default-branch checkout on
    Mac or mobile, the application shall anchor it in the leading slot with a
    soft borderless resting pad dimmer than selection, draw a vertical hairline
    divider in its trailing gutter when trailing peers or a drag placeholder
    share the row (omitting the divider when sole, narrow to one column, wrapped
    at row end, or adjacent to an expanded pile), keep fanned pile tiles bare,
    and span an expanded multi-host default-branch pile full-width. (Plus
    clarifying wording on `LAYOUT-2.242` for non-anchor tiles.)
- **Multi-host read & Attention CLI (`#1141`):**
  - `GIT-4.32`: `graftty worktree list --json` returns all worktrees in the
    resolved project across the local host and directly connected paired Macs,
    reporting host availability in `hosts[]` and optional bounded `--git`
    summaries.
  - `CONTEXT-126`: `graftty context show --worktree <target>` resolves local and
    directly paired remote worktrees and returns retained brief, decisions,
    revisions, and pending Attention items without modifying delivery state.
  - `ATTN-1.32`: `graftty attention list|answer|dismiss` inspects, answers (by
    exact `--occurrence`), and dismisses Attention asks and notices on local or
    paired remote worktrees, recording agent-authored answers with `.agent`
    source so they are never styled as human words.
- **Safe cleanup (`#1142`):**
  - `GIT-4.33`: `graftty worktree remove --dry-run` reports eligibility without
    deleting, and boolean `--if-merged` refuses removal unless the worktree's
    live `HEAD` is merged (verified via live-HEAD PR merge status or
    `git merge-base --is-ancestor HEAD <defaultRef>`).
- **Routing & quiet delivery (`#1140`):**
  - `TEAM-1.14`–`TEAM-1.17`: `TeamEventRoutingPreferences` persists opt-in
    routing and `wake`/`quiet` delivery modes for `autoTrackFailed`,
    `worktreeAskPending` (debounced), `worktreeBlockerChanged` (`blocked`,
    `unblocked`, `check_failed` / `checkFailed`), and `agentLifecycle`,
    defaulting new rows to no recipients and `quiet` delivery.
  - `TEAM-11.15`–`TEAM-11.16`: `TeamDeliveryPipeline` leaves all-`quiet` pending
    rows queued without waking the target agent, delivers them together on the
    next wake or turn, and coalesces rapid automated `wake` system events.
- **MCP wrapper (`#1143`):**
  - `AGENT-6.319`–`AGENT-6.320`: `graftty mcp` exposes the focused read/write
    Graftty tool set over stdio JSON-RPC with accurate
    `readOnlyHint`/`destructiveHint` annotations, binds caller worktree and
    agent identity exclusively from its launch environment, and is registered by
    `AgentPluginInstaller` for Codex, Claude, and Antigravity.

---

## Phased rollout (PR slices & stack order)

Independent PRs targeting `main`:
- **PR `#1139` (Slice 1 — Pinned Agents anchor styling, Option A, Mac + mobile):**
  `GrafttyCommandUI` single-pass `LazyVGrid` gutter divider + `PinnedTileChrome`
  resting pad + `PinnedTile.shelfColumns` reconciliation + snapshot/mobile tests
  (`LAYOUT-2.330`).
- **PR `#1140` (Slice 4 — Opt-in routing events & quiet vs. wake delivery):**
  `TeamInboxDeliveryMode` + `TeamDeliveryPipeline` quiet/coalesce behavior +
  4 new `RoutableEvent` producers + `ChannelRoutingMatrixView` Settings UI
  (`TEAM-1.14`–`1.17`, `TEAM-11.15`–`11.16`).

Stacked CLI/MCP/docs chain (`#1141` → `#1142` → `#1143` → `#1144`):
1. **PR `#1141` (Slice 2 — Multi-host read & Attention CLI):**
   `graftty worktree list [--json] [--git]`, `graftty context show --worktree`,
   and `graftty attention list|answer|dismiss` with `.agent` provenance
   (`GIT-4.32`, `CONTEXT-126`, `ATTN-1.32`).
2. **PR `#1142` (Slice 3 — Safe cleanup guards, stacked on `#1141`):**
   `graftty worktree remove --dry-run --if-merged` (`GIT-4.33`).
3. **PR `#1143` (Slice 5 — Thin `graftty mcp` stdio wrapper & plugin registration, stacked on `#1142`):**
   Stdio JSON-RPC server over shared `GrafttyKit` handlers, env-bound caller
   identity, tool annotations, and Codex/Claude/Antigravity plugin manifests
   (`AGENT-6.319`–`320`).
4. **PR `#1144` (Slice 6 — Skill docs & `GRAFTTY.md` role recipes, stacked on `#1143`):**
   Update `graftty-team` skill, `docs/cli.md`, and `docs/agents.md`.

## Verification plan

- Follow RED/GREEN TDD (`@spec` test first → implement → `scripts/swiftpm test` →
  `scripts/generate-specs.py` → commit updated `SPECS.md`).
- Keep non-Apple unit tests Linux-compatible (`GrafttyKitTests` outside `Apple/`).
- Verify Mac + GrafttyMobile UI for Slice 1 in both Dark and Light mode, single
  host and multi-host pile, 1-row and 2+-row wrapping, and drag-to-reorder.
- Verify remote Mac behavior for Slices 2–3 with connected, sleeping/unreachable,
  and older-version peers.
- Verify `graftty mcp` stdio handshake (`initialize`, `tools/list`, `tools/call`)
  and env-bound caller identity in unit tests, plus live tool discovery across
  Codex, Claude, and Antigravity plugins.
- Run `/code-review xhigh --fix` before opening each PR.
