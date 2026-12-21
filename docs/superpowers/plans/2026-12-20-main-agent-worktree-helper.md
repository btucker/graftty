# Main Agent Worktree Helper — Swarm Implementation Plan

Date: 2026-12-20
Spec: `docs/superpowers/specs/2026-12-20-main-agent-worktree-helper-design.md`
Applies to: Mac, GrafttyMobile (iPhone & iPad), Linux headless host, CLI, and Agent Plugins

## Goal

Ship the neutral worktree-helper toolkit, opt-in Quiet/Wake event routing, `graftty mcp` stdio server, and Option A **Pinned Agents** anchor styling as 6 clean, independently testable PRs organized into **3 parallel swarm waves** with strict file ownership and zero wasted merge conflicts.

## Key Research Findings Baked Into This Plan

1. **Zero new multi-host read RPC needed on Mac:** `RemoteMacsModel.worktreePanesByRemote` already mirrors live `WorktreePanes` (brief, PR badge, stats, attention, agents, pinned, queue) for every connected paired Mac and Linux runner, and `WorktreeManagementRequest.worktreeDetail` already fetches remote cold history.
2. **Exact `.agent` provenance already built into `WorktreePromptContent`:** Wrapping CLI `attention answer` text in a single-line `<graftty-peer-message agent="<escapedSender>" graftty-history-encoding="xml-v1"><escapedLine></graftty-peer-message>` guarantees `WorktreeHistory.UserInput.source == .agent(sender)` (`isFromUser == false`), keeping "Your words" (`CONTEXT-115`) strictly human.
3. **`MCP` Swift SDK is already linked in `GrafttyKit`:** `Package.swift:200` already depends on `.product(name: "MCP", package: "swift-sdk")`. `GrafttyMCPServer` lives in `Sources/GrafttyKit/MCP/` (Linux-testable, zero `Package.swift` changes).
4. **Exact provider plugin MCP manifest filenames:** Codex & Claude share `.mcp.json` (via symlink + `"mcpServers": "./.mcp.json"` in `plugin.json`); native Antigravity loads `mcp_config.json` at plugin root (verified against `agy plugin validate`). MCP `"command"` uses raw `grafttyCLIPath` (unquoted for `execve`).
5. **Single-pass `LazyVGrid` anchor layout:** Keeping the `isMainCheckout` anchor inside `PinnedTileShelfContent`'s `LazyVGrid` (reconciled with `PinnedTile.shelfColumns`) with a trailing gutter hairline overlay guarantees identical column alignment, full-width row-2 wrapping, untouched drag hit-testing, and clean 1-column/expanded-pile suppression (no reserved column or horizontal divider).
6. **Spec ID allocations & PR stack verified against `SPECS.md`:**
   - PR `#1139` (Slice 1): `LAYOUT-2.330` (plus minor non-contradictory wording tweak on `LAYOUT-2.242`)
   - PR `#1140` (Slice 4): `TEAM-1.14`–`1.17`, `TEAM-11.15`–`11.16`
   - PR `#1141` (Slice 2): `GIT-4.32`, `CONTEXT-126`, `ATTN-1.32`
   - PR `#1142` (Slice 3, stacked on `#1141`): `GIT-4.33`
   - PR `#1143` (Slice 5, stacked on `#1142`): `AGENT-6.319`–`320`
   - PR `#1144` (Slice 6, stacked on `#1143`): Skill docs & `GRAFTTY.md` recipes
   - Stack order: `#1141` → `#1142` → `#1143` → `#1144` (with `#1139` and `#1140` independent on `main`).

---

## Swarm Wave Architecture & File Ownership

```
Wave 1 (Parallel — 3 independent PRs on main)
  ├── Worker 1: PR #1139 (Slice 1) — Pinned Agents Anchor UI (Option A, Mac + Mobile)
  ├── Worker 2: PR #1141 (Slice 2) — Multi-Host Read & Attention CLI + .agent Provenance
  └── Worker 3: PR #1140 (Slice 4) — Opt-In Lifecycle Events + Quiet/Wake + 2s Coalescing

Stacked Chain (#1141 → #1142 → #1143 → #1144)
  ├── Wave 2 · Worker 4: PR #1142 (Slice 3, on #1141) — Safe Cleanup (`worktree remove --dry-run --if-merged`)
  ├── Wave 2 · Worker 5: PR #1143 (Slice 5, on #1142) — Thin `graftty mcp` Stdio Server + 3-Provider Plugins
  └── Wave 3 · Worker 6: PR #1144 (Slice 6, on #1143) — `graftty-team` Skill Updates & `GRAFTTY.md` Recipes
```

**Why this wave split avoids merge pain:**
- Slices 2 and 3 both edit the control-socket hotspot files (`NotificationMessage.swift`, `ControlCapability.swift`, `ControlRequestCore.swift`, `SocketRequestRouter.swift`, `Worktree.swift`, `ControlSocketWireFixtureTests.swift`). Sequencing Slice 3 right after Slice 2 eliminates rebasing across exhaustive enum switches.
- Slice 1 (`GrafttyCommandUI` + sidebar tile rendering) and Slice 4 (`Teams/` + `Settings/`) are completely disjoint from Slice 2 except two tiny non-overlapping regions (`ControlRequestCore.swift` and generated `SPECS.md`, which each PR regenerates with `scripts/generate-specs.py`).
- Every worker runs `scripts/swiftpm test` (serialized automatically via Graftty's shared SwiftPM lock), `scripts/generate-specs.py`, and `/code-review xhigh --fix` before opening its PR.

---

## Detailed Slice Blueprints

### Wave 1 · Worker 1 — Slice 1 (`#1139`): Pinned Agents Anchor Styling (Option A, Mac + GrafttyMobile)

**Spec ID:** `LAYOUT-2.330` (and minor clarifying adjustment to `LAYOUT-2.242` text so non-anchor tiles stay bare while the anchor carries its soft resting pad).

**Owned files:**
- `Sources/GrafttyCommandUI/PinnedTileFace.swift`
  - Add `isAnchor: Bool = false` to `PinnedTileChrome` and `PinnedTileFace.init`.
  - In `.background`: keep `if isSelected` unchanged; add `else if isAnchor` soft concentric fill (`Color.white.opacity(0.06)` dark, `Color.white.opacity(0.48)` light, borderless/shadowless).
- `Sources/GrafttyCommandUI/PinnedTilePileView.swift`
  - Add `isAnchor: Bool = false` to `PinnedTilePileFace.init` and forward to `PinnedTileChrome`.
  - In `PinnedTileShelfContent`: track `shelfWidth` via `.onGeometryChange`, resolve sparse columns and column count together through `PinnedTile.shelfColumns` + `PinnedTileShelfSlotSplit.resolvedShelfLayout`, and attach a trailing gutter 1pt vertical hairline overlay (`Color.primary.opacity(isDark ? 0.14 : 0.12)`, `.padding(.vertical, 10)`, offset to exact gutter midpoint, `.allowsHitTesting(false)`, `.accessibilityHidden(true)`) at `split.anchorDividerSlotIndex(columnCount:)`.
- `Sources/GrafttyCommandUI/PinnedTileDropPreview.swift`
  - Add `PinnedTileShelfSlotSplit.anchorDividerSlotIndex(columnCount:) -> Int?`: returns `anchorCount - 1` iff `anchorCount > 0 && anchorCount < before.count && columnCount > 1 && anchorCount % columnCount != 0`.
- `Sources/Graftty/Views/SidebarView.swift`
  - Pass `isAnchor: row.row.isMainCheckout` for top-level `single` tiles and `isAnchor: pile.isMainCheckout` for `pile` tiles; pass `isAnchor: false` for `fanned` tiles inside `PinnedTilePileTray`.
- `Sources/Graftty/Views/RemoteMacsSection.swift`
  - Add `var isAnchorTile = false` on `SingleRow` and forward to `PinnedTileFace`.
- `Sources/GrafttyMobileKit/UI/WorktreeListContent.swift`
  - Mirror Mac `isAnchor` forwarding (`single` = `row.row.isMainCheckout`, `pile` = `pile.isMainCheckout`, `fanned` = `false`) and share `PinnedTile.mobileColumns(isPhone:)`.

**Tests (TDD RED → GREEN):**
- `Tests/GrafttyCommandUITests/PinnedTileDropPreviewTests.swift`: pure unit tests for `anchorDividerSlotIndex(columnCount:)`, `columnCount(forWidth:columns:spacing:)`, and `resolvedShelfLayout(...)` (sole anchor, anchor + peers, collapsed/expanded anchor pile, expanded peer pile, drag placeholder enter/exit, 1-column narrow fallback, multi-anchor row wrap, Mac + iPhone + iPad widths).
- `Tests/GrafttyCommandUITests/PinnedTileShelfTests.swift`: `@Test("@spec LAYOUT-2.330: ...")` verifying pixel contrast `bare < anchor < selected` in dark & light modes for single tile and pile, plus gutter hairline presence/absence across Mac and mobile scenarios with deterministic geometry injection and live `onGeometryChange` observation.
- `Tests/GrafttyMobileKitTests/UI/WorktreeListContentTests.swift`: UIKit mobile smoke test verifying default-branch anchor slot ordering and narrow 1-column fallback.

---

### Wave 1 · Worker 2 — Slice 2 (`#1141`): Cross-Worktree & Multi-Host Read + Attention CLI

**Spec IDs:** `GIT-4.32` (`worktree list --json [--git]`), `CONTEXT-126` (`context show --worktree`), `ATTN-1.32` (`attention list|answer|dismiss` + `.agent` provenance).

**Owned files:**
- `Sources/GrafttyKit/Notification/WorktreeSummaryModels.swift` *(new)*
  - `WorktreeListItem`, `WorktreeGitStatus` (populated only with `--git`, bounded to 200 changed paths), `AttentionListItem`, `WorktreeContextShowResult`.
- `Sources/GrafttyProtocol/WorktreeManagementEnvelope.swift`
  - Add optional `sender: String? = nil` to `WorktreeManagementRequest.answerRequest` (`decodeIfPresent`/`encodeIfPresent` for backwards-compat).
- `Sources/GrafttyKit/Notification/AttentionExplainDelivery.swift`
  - Add `sender: String? = nil` to `AttentionAnswerDelivery.deliver(...)`. When `sender != nil`, XML-escape `& " < >` in both `sender` and single-line body (truncating before wrap so closing tag is never clipped) and wrap in `<graftty-peer-message agent="<sender>" graftty-history-encoding="xml-v1"><body></graftty-peer-message>`. Human UI callers pass `nil` and stay `.user`.
- `Sources/GrafttyKit/Notification/NotificationMessage.swift`
  - Add `NotificationMessage` cases: `.listWorktrees(project:remote:includeGit:)`, `.showWorktreeContext(target:remote:)`, `.listAttention(worktree:remote:)`, `.answerAttention(target:remote:paneID:occurrence:text:callerWorktree:callerAgentID:)`, `.dismissAttention(target:remote:paneID:occurrence:)`.
  - Add `ResponseMessage` cases: `.worktreeList([WorktreeListItem])`, `.worktreeContext(WorktreeContextShowResult)`, `.attentionList([AttentionListItem])`.
  - Add `.answerAttention` to `hostConfirmationTimeoutSeconds` (`75`s).
- `Sources/GrafttyKit/Notification/ControlCapability.swift`
  - Make `legacyProbe: NotificationMessage?` optional (cleaner for post-`ATTN-2.27` capabilities).
  - Add `.worktreeList = "worktree_list"` and `.attentionControl = "attention_control"`.
- `Sources/GrafttyKit/Notification/ControlRequestCore.swift`
  - Dispatch the 5 new cases through narrow `ControlPlatform` hooks shared by Mac and headless Linux.
- `Sources/Graftty/App/SocketRequestRouter.swift`
  - Implement Mac multi-host aggregation using local `appState` + `statsStore` + `prStatusStore` + `remoteMacsModel.worktreePanesByRemote` (and `.worktreeDetail` for remote cold context, `.answerRequest` / `.acknowledgeOccurrence` for remote Attention).
  - Authorize `.answerAttention` semantically once in `SocketRequestRouter` (avoiding double-prompting on inner `.sendPane`), while keeping read-only queries prompt-free.
  - Pre-wrap remote answers safely if forwarding to an older remote host without `sender` support (avoiding double-wrap).
- `Sources/GrafttyKit/Host/HeadlessHostControl.swift` & `HeadlessControlPlatform.swift`
  - Support local worktrees on Linux runners; return a clear error when `--remote` is requested.
- `Sources/GrafttyCLI/Worktree.swift`: add `WorktreeList` (`--project`, `--remote`, `--local-only`, `--git`, `--json`).
- `Sources/GrafttyCLI/Context.swift`: extend `ContextShow` with `--worktree` and `--remote` (preserving private file handoff when both are omitted).
- `Sources/GrafttyCLI/Attention.swift`: add `AttentionList`, `AttentionAnswer` (`--occurrence`, `--option` / `--text` / `--stdin`), and `AttentionDismiss` (`--occurrence` / `--all-notices`).

**Tests (TDD RED → GREEN, keeping non-Apple tests Linux-compatible):**
- `Tests/GrafttyProtocolTests/WorktreeHistoryTests.swift` (single-line `<graftty-peer-message>` provenance + literal closing-tag escape test → `.agent`, `isFromUser == false`).
- `Tests/GrafttyKitTests/Notification/ControlSocketWireFixtureTests.swift`, `NotificationMessageTests.swift`, `ControlCapabilityTests.swift`, `AttentionExplainDeliveryTests.swift`, `ControlRequestCoreTests.swift`.
- `Tests/GrafttyKitTests/Host/HeadlessHostRuntimeTests.swift`.
- `Tests/GrafttyTests/Specs/CLIWorktreeListTests.swift` *(new)*, `ContextUpdateCLITests.swift`, `AttentionControlCLITests.swift` *(new)*, `CLICapabilityProbeTests.swift`, `SocketRouterCharacterizationTests.swift`, `WorktreeManagementWireTests.swift`.

---

### Wave 1 · Worker 3 — Slice 4 (`#1140`): Opt-In Lifecycle Events, Quiet vs. Wake Delivery & 2s Coalescing

**Spec IDs:** `TEAM-1.14`–`TEAM-1.17`, `TEAM-11.15`–`TEAM-11.16`.

**Owned files:**
- `Sources/GrafttyKit/Teams/TeamInbox.swift`
  - Add `TeamInboxDeliveryMode` (`wake`, `quiet`) and optional `deliveryMode: TeamInboxDeliveryMode?` (`"delivery_mode"`, omitted when `.wake` for JSONL backwards-compat).
- `Sources/GrafttyKit/Teams/TeamEventRoutingPreferences.swift`
  - Preserve explicit field-by-field `Codable` + `RawRepresentable` (no recursion!).
  - Add 4 opt-in `RecipientSet` properties defaulting to `[]`: `autoTrackFailed`, `worktreeAskPending`, `worktreeBlockerChanged`, `agentLifecycle`.
  - Add additive `deliveryModes: [String: TeamInboxDeliveryMode]` with `deliveryMode(for:)` / `setDeliveryMode(_:for:)` (existing PR rows default `.wake`, new lifecycle rows default `.quiet`; normalized `Equatable`).
- `Sources/GrafttyKit/Teams/TeamEvents.swift` & `RoutableEvent.swift`
  - Add 4 wire types (`auto_track_failed`, `worktree_ask_pending`, `worktree_blocker_changed`, `agent_lifecycle`), clean up stale `mergabilityChanged` comment, wire `recipientSet(in:)`, `deliveryMode(in:)`, `defaultBody(attrs:)`.
- `Sources/GrafttyKit/Teams/TeamEventDispatcher.swift`
  - Pass resolved `deliveryMode` when appending routable events.
  - Keep `dispatchAutoTrackHandoff` writing `auto_track_handoff` to `handoff.path` (`GIT-6.11`/`6.15`), then fan `auto_track_failed` to routed recipients excluding `handoff.path`.
  - Add `dispatchWorktreeBlockerChanged`, `dispatchAgentLifecycle`, `dispatchWorktreeAskPending`.
- `Sources/GrafttyKit/Teams/WorktreeAskPendingTracker.swift` *(new)*
  - Pure debounced tracker (default 5 min in production, injectable `now`/`debounce` for tests), suppresses pre-launch stale asks, cancels on answer/resume/dismiss, fires once per `occurrence`.
  - Wire into Mac `NativeTeamDelivery.swift` (2s `lifecycleTicker`) and Linux `HostTeamDelivery.swift` (next to `WorktreeCheck.deliverDue`).
- Blocker & agent lifecycle producer hooks:
  - Blocker transitions (`blocked` / `unblocked` / `check_failed` (`checkFailed`)): `ControlRequestCore.swift` (`worktreeQueue`), `SidebarView.swift` / `MainWindow.swift` (`applyMenuAction`), `GrafttyApp+WebRTCHostChannels.swift` (`setWorktreeQueue`), `HeadlessHostControl.swift` (`setWorktreeQueue`).
  - Agent lifecycle (`completed` / `exited` / `failed` / `closed`): single choke point in `AgentControl.save(_:path:platform:)` right after `saveStateNow()`.
- Quiet delivery & 2s wake coalescing:
  - `Sources/Graftty/App/GrafttyApp+TeamDelivery.swift`: filter `!message.isQuiet` in `claimRecipientWorktrees` and `retryNativeDeliveryForPresenceWorktrees` so quiet rows never wake sleeping worktrees.
  - `Sources/GrafttyKit/Teams/TeamDeliveryPipeline.swift`:
    - Skip wake when all unread rows are `.quiet`; select agent from wake rows only; piggyback deliverable `.quiet` rows onto already-scheduled wake deliveries.
    - Add injectable `systemEventCoalesceDelay` (`.seconds(2)` in production, `.zero` override in fast tests) with fixed-window coalescing for normal-priority system rows (`from.isSystem && priority == .normal`) and immediate cancellation when a peer or `.urgent` message arrives.
  - `Sources/GrafttyKit/Teams/TeamHookRenderer.swift` & `ControlRequestCore.swift`: deliver & acknowledge `.quiet` rows on `UserPromptSubmit` (preserving `pendingBeforeWatermarkIDs` for any unconsumed `.wake` rows).
- Settings UI:
  - `Sources/Graftty/Views/Settings/ChannelRoutingMatrixView.swift`: add 4 new rows + 5th `"Delivery"` column (`Wake` / `Quiet` picker, disabled when row has no recipients).
  - `Sources/Graftty/Views/Settings/AgentsSettingsPane.swift` & `ActivityFeedRow.swift`: helper copy, variable docs, activity icons.

**Tests (TDD RED → GREEN, Linux-compatible in `GrafttyKitTests`):**
- `Tests/GrafttyKitTests/Teams/TeamEventRoutingPreferencesTests.swift`, `RoutableEventTests.swift`, `TeamEventDispatcherTests.swift`, `WorktreeAskPendingTrackerTests.swift` *(new)*, `TeamInboxTests.swift`, `TeamDeliveryPipelineTests.swift`, `TeamHookRendererTests.swift`, `ClaudePeerDeliveryServiceTests.swift`.
- `Tests/GrafttyTests/Specs/IdleDeliveryTests.swift`, `Tests/GrafttyTests/Settings/AgentsSettingsPaneTests.swift`.

---

### Wave 2 · Worker 4 — Slice 3 (`#1142`, stacked on `#1141`): Safe Cleanup (`graftty worktree remove --dry-run --if-merged`)

*(Stacked on `#1141` / Slice 2 so control-socket files have zero conflicts.)*

**Spec ID:** `GIT-4.33`.

**Owned files:**
- `Sources/GrafttyKit/Notification/NotificationMessage.swift`
  - Extend `.removeWorktree(worktreePath:force:pinned:dryRun:ifMerged:)` (boolean `ifMerged`, default `false` via `decodeIfPresent`).
  - Add `WorktreeRemoveDryRunResult` + `ResponseMessage.worktreeRemoveDryRun(WorktreeRemoveDryRunResult)`.
- `Sources/GrafttyKit/Notification/ControlCapability.swift`
  - Add `.worktreeRemovePreflight = "worktree_remove_preflight"`.
- `Sources/GrafttyKit/Notification/CLIWorktreeRemovalRequestHandler.swift`
  - Add `prState(for:)` and `defaultBranchRef(for:)` to `CLIWorktreeRemovalPlatform` (implemented on Mac `WorktreeManagement` and `HeadlessWorktreeLifecycle`).
  - Add `preflight(...)` checking main/pinned/in-flight/dirty + boolean `--if-merged` (true when `PRStatusStore` reports the live `HEAD` PR as `.merged` OR `git merge-base --is-ancestor HEAD <defaultRef>` succeeds against the default branch ref; fails closed otherwise).
  - `--dry-run` returns `.worktreeRemoveDryRun` without waking or deleting.
  - `--if-merged` gates both admission and background Task recheck before `deleteWorktree`.
- `Sources/GrafttyCLI/Worktree.swift`
  - Add `--dry-run`, boolean `--if-merged`, and `--json` to `WorktreeRemove`; probe `[.worktreePinnedRemoval, .worktreeRemovePreflight]` whenever `dryRun || ifMerged` is set so older apps cannot silently ignore safety flags.

**Tests (TDD RED → GREEN):**
- `Tests/GrafttyKitTests/Notification/ControlSocketWireFixtureTests.swift`, `NotificationMessageTests.swift`, `ControlRequestCoreTests.swift`.
- `Tests/GrafttyKitTests/Host/HeadlessWorktreeLifecycleTests.swift`.
- `Tests/GrafttyTests/Specs/CLIWorktreeRemovalTests.swift`, `CLICapabilityProbeTests.swift`.

---

### Wave 2 · Worker 5 — Slice 5 (`#1143`, stacked on `#1142`): Thin `graftty mcp` Stdio Server & 3-Provider Plugins

*(Stacked on `#1142` so `worktree_remove` exposes the final boolean `dryRun`/`ifMerged` args cleanly.)*

**Spec IDs:** `AGENT-6.319` (MCP server + env-bound caller identity + annotations), `AGENT-6.320` (Codex/Claude/Antigravity plugin registration).

**Owned files:**
- `Sources/GrafttyKit/MCP/GrafttyMCPServer.swift` *(new)*
  - Uses existing `MCP` Swift SDK (`MCP.Server` + injectable `transport: any Transport = StdioTransport()`).
  - Exposes the 13 focused tools (`worktree_list`, `context_show`, `attention_list`, `team_list`, `agent_list`, `agent_show`, `pane_show`, `context_update`, `team_send`, `agent_add`, `attention_answer`, `attention_dismiss`, `worktree_remove`) with strict `readOnlyHint` / `destructiveHint` / `idempotentHint` annotations.
  - Captures `CallerIdentity` strictly from launch environment (`ZMX_SESSION`, `GRAFTTY_AGENT_ID`, `GRAFTTY_MANAGED_AGENT_ID`, `GRAFTTY_ASSIGNMENT_ID`, provider session env vars, `PWD`); ignores any spoofed caller args.
- `Sources/GrafttyCLI/MCP.swift` *(new)* & `Sources/GrafttyCLI/CLI.swift`
  - Register `MCPCommand` (`commandName: "mcp"`, `AsyncParsableCommand`) wrapped in `withCLIInterruptCancellation`, bridging onto shared socket/handoff operations off the cooperative pool (`Task.detached`) with strict stdout hygiene (logs to stderr only).
- `Sources/GrafttyKit/AgentPlugins/`:
  - `codex/plugins/graftty/.codex-plugin/plugin.json` (shared with Claude via symlink): add `"mcpServers": "./.mcp.json"`.
  - `codex/plugins/graftty/.mcp.json` *(new)* + symlink `claude/plugins/graftty/.mcp.json`.
  - `antigravity/mcp_config.json` *(new)*.
- `Sources/GrafttyKit/Teams/AgentPluginInstaller.swift`
  - Add `materializeMCPConfig(at:)` rewriting `"command": "graftty"` to raw unquoted `grafttyCLIPath` (for `execve`), wire into `prepare()` (including regular-file check) and `installAntigravity()`, and bump `integrationRevision` (`11` → `12`).

**Tests (TDD RED → GREEN):**
- `Tests/GrafttyKitTests/MCP/GrafttyMCPServerTests.swift` *(new, Linux-compatible)*: in-memory `Transport` tests for `initialize`, `tools/list` annotations, `tools/call` dispatch + error isolation, and spoofed caller-arg rejection.
- `Tests/GrafttyKitTests/Teams/AgentPluginInstallerTests.swift`: `.mcp.json` (Codex/Claude) + `mcp_config.json` (Antigravity) materialization with unquoted paths containing spaces, independent plugin caching (`AGENT-6.29`), and auto-install tests.
- `Tests/GrafttyTests/Specs/MCPCLITests.swift` *(new)*: CLI parsing & `CallerIdentity` env capture.
- Manual check on Mac: `agy plugin validate --strict` against staged Antigravity plugin dir.

---

### Wave 3 · Worker 6 — Slice 6 (`#1144`, stacked on `#1143`): Skill Docs & `GRAFTTY.md` Role Recipes

**Owned files:**
- `Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty-team/SKILL.md` (shared via symlink with Claude & copied to Antigravity; preserve all `AGENT-6.45` test assertions).
- `Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty-team/references/worktrees.md`.
- `docs/agents.md` (3 optional copy-paste `GRAFTTY.md` recipes: *Quiet portfolio desk*, *Hygiene butler*, *Active dispatcher & triage lead*; opt-in Quiet/Wake routing docs; MCP server note; untrusted-data trust boundary).
- `docs/cli.md` (new `worktree list`, `worktree remove --dry-run --if-merged`, `context show --worktree`, `attention list|answer|dismiss`, `mcp` entries).
- Update `Tests/GrafttyKitTests/Teams/AgentPluginInstallerTests.swift` skill assertion verifying MCP tools, CLI fallbacks, and trust boundary guidance.

---

## Global Swarm Verification Rules (Every Worker)

1. **TDD first:** Add failing `@spec` test(s) first (RED) → minimal implementation (GREEN).
2. **Test gate:** Run `scripts/swiftpm test` (uses Graftty's serialized shared build lock — never pass `--skip-build`).
3. **Specs gate:** Run `scripts/generate-specs.py` and commit regenerated `SPECS.md`. Verify `scripts/check-linux-test-allowlist.py` passes (never add to `linuxPendingKitTests`).
4. **Review gate:** Run `/code-review xhigh --fix` before opening/updating each PR.
5. **Stopping place:** Commit, push, and open a draft PR (or target the agreed integration branch).
