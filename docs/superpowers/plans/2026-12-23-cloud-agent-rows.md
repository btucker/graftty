# Cloud Agent Rows Implementation Plan (1 of 6)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Cloud agents, starting with Claude Platform sessions and schedules, appear by themselves as worktree rows on the Mac, open into chat, and can be pinned, renamed and hidden.

**Architecture:** A main-actor `CloudAgentStore` polls each Claude connection through a read-only `ClaudeCloudAgentSource`, folds sessions and deployments into `CloudAgentRecord`s (one per session, or one per deployment), and projects them to `WorktreePanes`. `SidebarView` merges those rows beside paired-Mac rows. A separate selection opens `CloudAgentView`, which reuses `AgentChatView`.

**Tech Stack:** Swift, SwiftUI, Swift Testing, Claude Managed Agents REST API (`managed-agents-2026-04-01`).

**Spec:** `docs/superpowers/specs/2026-12-23-cloud-agents-as-worktrees-design.md`

## Where this fits

Each plan ships alone. Write the next one when the previous merges.

1. **This plan.** Discovery, rows, chat, schedules as one row, pin, rename, hide.
2. Drag order, Remove (archive), Set Branch and PR badge, assign to project, moving existing sessions out of the Cloud Agents menu.
3. Paired Macs, iPhone and iPad.
4. Delegation from Add Worktree, the CLI and Graftty MCP (`agent_add` gains `remote`), plus local checkout.
5. Two-way team messaging and its permissions.
6. Creating and managing schedules from the app, the CLI and Graftty MCP (`agent_add` with `schedule`, `schedule_list`, `schedule_update`, `schedule_run`), memory between runs, result delivery.

Codex Cloud rows follow as a separate plan, using the same source, row and chat pieces.

## Global Constraints

- Discovery is read-only: every request it makes is a `GET`.
- Never write keys, tokens, workspace IDs or AWS profile names to logs, feeds, worktree context or the repository. Test fixtures use invented IDs.
- Show unarchived sessions active in the last 14 days, plus any pinned or adopted.
- Poll every 30 seconds while the app is active and every 2 minutes otherwise, with backoff. One slow connection must not block another.
- An empty or failed response never removes pinned rows.
- Codex Cloud behaves as it does today in this plan. One factory maps a connection to its source and returns nil for Codex until it has one; do not test `isCodex` elsewhere in new code.
- Rows stay on this Mac: do not add them to `RemoteMacsModel`, `iconStore.projects`, the panes feed or the web feed.
- Call them "cloud agents" everywhere people read: UI copy, `@spec` text, docs and CLI help. New code uses `CloudAgent…` names. Never "Cloud Chat", "cloud row" or "cloud worktree" in copy. Name the provider only where it matters, such as connection setup or an error.
- Requirements use the new `CLOUD-1.x` prefix in `@Test` titles. No literal double quotes in `@spec` titles. After each task run `scripts/generate-specs.py` and commit `SPECS.md`.
- Build and test only through `scripts/swiftpm`, always filtered: the unfiltered local suite can hang in Ghostty tests. Confirm the named test's own passed line.
- Encapsulate and compose (requested by the user):
  - Only `CloudClient` and `ClaudeCloudAgentSource` know Claude's URLs, JSON and event names for listing. `CloudAgentStore` depends on a small `CloudAgentSource` protocol (`snapshot(full:refreshing:)`, `phase(of:)`), which `ClaudeCloudAgentSource` implements.
  - Codex Cloud will later become rows the same way, so nothing outside a source may assume Claude. Records, rows and store use neutral names. `CloudAgentSource` declares `capabilities: Set<CloudAgentCapability>` (`schedules`, `agentFilter`, `interrupt`, `files`), and menus and settings read those instead of testing the provider. A source without schedules returns empty lists. `CloudAgentSession.agentID` and `agentName` are optional. `CloudAgentInfo.provider` (`claude` or `codex`) picks the icon.
  - Folding, visibility, poll timing and row projection are pure functions, separate from polling and saving.
  - The sidebar resolves who owns a row in one place, `SidebarRowOwner` (`local`, `pairedMac`, `cloud`, `unreachable`), and switches on it. Do not scatter `row.cloud != nil` checks.
  - Cloud rows, tiles, menus and the detail view live in their own files and receive values and closures. They do not reach into `SidebarView` or `MainWindow` state.
  - Share code with Graftty hosts by default (requested by the user). Cloud agents and paired hosts use the same row, tile, status, hover card, drop target, menu building blocks and `AgentChatView`. Write cloud-only code just for what differs: the provider source, record folding, and actions that go to the provider instead of a host. If a cloud view starts to repeat a paired-host view, extract the common part instead.
  - Shared views take values and closures. They must not mention `RemoteMac`, `RemoteMacsModel` or any cloud type.
  - Shared behavior, such as chat preview loading, becomes one reusable piece used by both callers, not a copy.
- Kit code is macOS-only: wrap new `CloudAgents` files in `#if os(macOS)` and put their tests in `Tests/GrafttyKitTests/Apple/`.

## Review Focus

- Expired AWS sign-in during a background poll: rows dim with a reason; no browser window opens. (Task 3)
- A session with no title, or one that is hundreds of characters or several lines: the row shows a short single-line name. (Task 2)
- A removed or edited connection while its poll is in flight: the late answer does not bring rows back. (Task 3)
- A shared workspace with thousands of old sessions: polling stays bounded and rows still appear. (Task 1)
- A new run starts while an older run waits for approval: both stay visible and the answer reaches the older run. (Task 6)

## Files

| File | Responsibility |
|---|---|
| Create `Sources/GrafttyKit/CloudAgents/ClaudeCloudAgentSource.swift` | Provider DTOs and read-only listing |
| Create `Sources/GrafttyKit/CloudAgents/CloudAgentRecord.swift` | Records, folding and visibility; pure |
| Create `Sources/GrafttyKit/CloudAgents/CloudAgentStore.swift` | Polling, persistence, preferences |
| Create `Sources/GrafttyKit/CloudAgents/CloudAgentRows.swift` | Projection to `WorktreePanes` and `SidebarProject` |
| Create `Sources/GrafttyKit/CloudAgents/CloudAgentTimeline.swift` | One chat over several runs |
| Create `Sources/GrafttyProtocol/CloudAgentInfo.swift` | Cloud marker and phase on a row |
| Create `Sources/Graftty/Views/CloudAgents/CloudAgentView.swift` | Detail area for a selected cloud row |
| Create `Sources/Graftty/Views/CloudAgents/CloudAgentSidebarRow.swift` | List row, tile and context menu |
| Modify `CloudClient.swift`, `CloudChat.swift`, `CloudLibrary.swift` | Single-page reads, per-run approvals, chat for a record |
| Modify `WorktreePanes.swift`, `SidebarRowStatus.swift`, `PinnedTile.swift` | Carry and show the phase |
| Modify `SidebarView.swift`, `MainWindow.swift`, `CloudAgentSheet.swift`, `GrafttyApp.swift` | Merge, select, settings, start polling |

---

### Task 1: Read-only discovery

**Files:**
- Create: `Sources/GrafttyKit/CloudAgents/ClaudeCloudAgentSource.swift`, `Sources/GrafttyProtocol/CloudAgentInfo.swift` (phase only)
- Modify: `Sources/GrafttyKit/CloudAgents/CloudClient.swift`, `Sources/GrafttyKit/CloudAgents/CloudChat.swift` (`CloudHistory`)
- Test: `Tests/GrafttyKitTests/Apple/ClaudeCloudAgentSourceTests.swift`

**Interfaces:**
- Consumes: `CloudClient.init(_:unsavedKey:transport:)`, `CloudConnection.validID(_:)`
- Produces:

```swift
struct CloudAgentSession: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable { case rescheduling, running, idle, terminated }
    let id: String, title: String?, status: Status
    let createdAt: Date, updatedAt: Date
    let agentID: String?, agentName: String?
    let repositories: [String]        // github_repository resource URLs, in order
    let deploymentID: String?
}
struct CloudAgentDeployment: Codable, Sendable, Equatable {
    let id: String, name: String, agentID: String
    let isPaused: Bool, pausedByError: Bool, isScheduled: Bool
    let nextRun: Date?                // first of schedule.upcoming_runs_at
    let repositories: [String]
}
struct CloudAgentFailedRun: Codable, Sendable, Equatable { let deploymentID: String; let createdAt: Date; let message: String }
struct CloudAgentSnapshot: Sendable, Equatable {
    var sessions: [CloudAgentSession]
    var deployments: [CloudAgentDeployment]?   // nil: this read failed
    var failedRuns: [CloudAgentFailedRun]?           // nil: this read failed
}
protocol CloudAgentSource: Sendable { /* the two methods below */ }
struct ClaudeCloudAgentSource: CloudAgentSource {
    init(client: CloudClient)
    func snapshot(full: Bool, refreshing ids: Set<String>) async throws -> CloudAgentSnapshot
    func phase(of session: CloudAgentSession) async throws -> CloudAgentPhase
}
// in CloudAgentInfo.swift, shared with the row model:
public enum CloudAgentPhase: String, Codable, Sendable, Hashable { case working, needsApproval, budgetReached, finished, ended }
```

- [ ] **Step 1: Write the failing tests** using a recording transport that answers by path and fails the test for any method other than `GET`.

```swift
@Test("@spec CLOUD-1.1: When discovering cloud agents, the Mac shall list sessions, deployments and failed deployment runs using read-only requests.")
// two session pages, full: true → both sessions decoded, repositories and deploymentID kept; every request's httpMethod is GET
@Test("@spec CLOUD-1.2: While refreshing between full scans, the Mac shall read the newest page and individually refresh only known sessions missing from it.")
// full: false, refreshing ["sesn_old"] → exactly one GET sessions and one GET sessions/sesn_old
@Test("@spec CLOUD-1.3: If a workspace has more than 20 pages of sessions, then the Mac shall stop the scan at 20 pages.")
// transport always returns a new next_page → 20 session list requests
@Test("@spec CLOUD-1.4: If deployments cannot be read, then the Mac shall still report the sessions it read.")
// deployments → 403 → snapshot.deployments == nil, sessions non-empty
@Test("@spec CLOUD-1.5: When a session's activity changes, the Mac shall derive its phase from its newest events.", arguments: [...])
// idle + stop_reason requires_action → .needsApproval; idle + budget_reached → .budgetReached; idle + end_turn → .finished
// running with an unanswered evaluated_permission ask → .needsApproval; running → .working; terminated → .ended
```

Also assert `sessions/<id>` returning 404 omits that session without failing the snapshot, and that a row with an invalid ID or unknown status is skipped.

- [ ] **Step 2: Run** `scripts/swiftpm test --filter ClaudeCloudAgentSourceTests`. Expected: compile failure, `cannot find 'ClaudeCloudAgentSource'`.

- [ ] **Step 3: Implement.** Add to `CloudClient`:

```swift
func page(_ path: String, query: [String: String]) async throws -> (rows: [[String: Any]], next: String?)
func session(_ id: String) async throws -> [String: Any]?   // nil on 404
```

  - Session lists send `limit=100`. A full scan follows `next_page`, at most 20 pages.
  - Deployments: `deployments`, `limit=100`, all pages up to 20. Failed runs: `deployment_runs`, `has_error=true`, `limit=100`, first page only. Run these two concurrently with the sessions read.
  - Do not send bracketed filters such as `created_at[gte]`: `CloudConnection.request` percent-encodes values but not keys.
  - `phase` reads one page of `sessions/<id>/events` with `order=desc`, `limit=100`, reverses it and folds it through `CloudHistory`. It returns immediately for `terminated`. Expose the last stop reason from `CloudHistory` as `private(set) var stopReason: String?`, and treat `requires_action` as `.needsApproval` even when the asking event is older than the page.

- [ ] **Step 4: Run** the filter again, then `scripts/swiftpm test --filter CloudAgentTests`. Expected: both pass.
- [ ] **Step 5: Commit** `Discover Claude sessions and schedules read-only`.

---

### Task 2: Records, one row per schedule

**Files:**
- Create: `Sources/GrafttyKit/CloudAgents/CloudAgentRecord.swift`
- Test: `Tests/GrafttyKitTests/Apple/CloudAgentRecordTests.swift`

**Interfaces:**
- Consumes: Task 1 types
- Produces:

```swift
struct CloudAgentPreferences: Codable, Sendable, Equatable {
    var name: String?; var isPinned: Bool?; var isHidden = false; var isAdopted = false
}
struct CloudAgentRecord: Codable, Sendable, Equatable, Identifiable {
    enum Kind: Codable, Sendable, Equatable { case session, deployment(isScheduled: Bool) }
    let id: String                    // session ID, or deployment ID
    let connectionID: UUID
    let kind: Kind
    var title: String
    var runs: [CloudAgentSession]    // newest first; one element for .session
    var phase: CloudAgentPhase
    var nextRun: Date?
    var problem: String?              // failed start or provider pause
    var isPaused: Bool
    var repositories: [String]
    var agentID: String?
    var lastActivity: Date
    var preferences: CloudAgentPreferences
    var isPinned: Bool { preferences.isPinned ?? (kind == .deployment(isScheduled: true)) }
    var displayName: String { preferences.name ?? title }
    func isVisible(now: Date, hiddenAgents: Set<String>) -> Bool
}
enum CloudAgentFolding {
    static func records(from snapshot: CloudAgentSnapshot, isFull: Bool, previous: [CloudAgentRecord],
                        phases: [String: CloudAgentPhase], connectionID: UUID) -> [CloudAgentRecord]
}
```

- [ ] **Step 1: Write the failing tests.**

```swift
@Test("@spec CLOUD-1.6: When several sessions come from one deployment, the Mac shall show one cloud agent for that deployment.")
// three runs + one plain session → ids ["depl_1", "sesn_solo"]; runs newest first
@Test("@spec CLOUD-1.7: While a scheduled deployment has no saved pin choice, the Mac shall pin it without adopting it.")
// isPinned true, isAdopted false; preferences.isPinned = false → isPinned false; unscheduled deployment → false
@Test("@spec CLOUD-1.8: When any run of a schedule waits for approval, the schedule shall need approval even if a newer run is working.")
@Test("@spec CLOUD-1.9: If a scheduled run fails to start or the provider pauses the schedule, then the schedule shall report the problem.")
// failed run newer than newest session → problem == "A run couldn't start"; older → nil; pausedByError → "Claude paused this schedule"
@Test("@spec CLOUD-1.10: The Mac shall show cloud agents active within 14 days, plus pinned or adopted ones, except those hidden or belonging to an unchecked agent.")
// 13 days → true; 15 days → false; 15 days + pinned → true; hidden + pinned → false; unchecked + pinned → false
@Test("@spec CLOUD-1.11: If a response omits a pinned cloud agent, then the Mac shall keep its last known row.")
// partial snapshot keeps every previous record; full snapshot drops only records neither pinned nor adopted
@Test("@spec CLOUD-1.12: When a cloud session has no usable title, the Mac shall name it after its agent.")
// nil, "" and whitespace → agentName; "a\nb" → "a b"; 300 characters → 80
```

A schedule that has not run yet has `runs == []` and phase `.finished`. A session whose deployment is not in the list (archived) still groups by `deploymentID`, using the newest session's title and `.deployment(isScheduled: false)`. When `snapshot.deployments` is nil, keep each previous deployment's name, pin and schedule.

- [ ] **Step 2: Run** `scripts/swiftpm test --filter CloudAgentRecordTests`. Expected: compile failure.
- [ ] **Step 3: Implement.** Schedule phase is `.needsApproval` if any run in `phases` has it, else the newest run's phase. `lastActivity` is the greatest `updatedAt` across runs, or the deployment's `nextRun` when it has none. Preferences always carry over from `previous`.
- [ ] **Step 4: Run** the filter. Expected: PASS.
- [ ] **Step 5: Commit** `Fold scheduled runs into one cloud agent`.

---

### Task 3: Store, polling and persistence

**Files:**
- Create: `Sources/GrafttyKit/CloudAgents/CloudAgentStore.swift`
- Modify: `Sources/Graftty/GrafttyApp.swift` (start beside the existing `CloudLibrary.shared` publisher near line 765)
- Test: `Tests/GrafttyKitTests/Apple/CloudAgentStoreTests.swift`

**Interfaces:**
- Consumes: Tasks 1 and 2, `CloudLibrary.shared.$connections`
- Produces:

```swift
@MainActor public final class CloudAgentStore: ObservableObject {
    public static let shared: CloudAgentStore
    @Published private(set) var records: [CloudAgentRecord]
    @Published public private(set) var failures: [UUID: String]      // by connection ID
    init(file: URL, source: @escaping @Sendable (CloudConnection) -> (any CloudAgentSource)?, now: @escaping () -> Date)
    public func update(connections: [CloudConnection])   // starts, restarts and stops polls
    public func setActive(_ active: Bool)
    public func refresh(_ connectionID: UUID) async
    public func setPinned(_ pinned: Bool, id: String)    // pinning also adopts
    public func rename(_ name: String?, id: String)      // blank restores the title
    public func setHidden(_ hidden: Bool, id: String)
    public func adopt(_ id: String)
    public func setAgent(_ agentID: String, shown: Bool, connectionID: UUID)
    public func isAgentShown(_ agentID: String, connectionID: UUID) -> Bool
    public func hiddenRows(connectionID: UUID) -> [(id: String, name: String)]
    nonisolated static func delay(active: Bool, failures: Int) -> Duration
}
```

- [ ] **Step 1: Write the failing tests.**

```swift
@Test("@spec CLOUD-1.13: The Mac shall poll each cloud connection every 30 seconds while active and every 2 minutes otherwise, doubling the wait after each failure up to 10 minutes.")
// (true,0)=30s (false,0)=120s (true,1)=60s (true,3)=240s (true,9)=600s
@Test("@spec CLOUD-1.14: If a cloud connection cannot be read, then the Mac shall keep its rows and report the reason.")
// good refresh, then a throwing one → records unchanged, failures[id] set; next good refresh clears it
@Test("@spec CLOUD-1.15: When the Mac restarts offline, it shall restore cloud agents with their names, pins and hidden choices.")
@Test("@spec CLOUD-1.16: When a cloud connection is removed, the Mac shall drop its rows and ignore answers still in flight.")
// hold the transport on a continuation, call update(connections: []), release → records stays empty
@Test("@spec CLOUD-1.17: When a cloud session's activity time is unchanged, the Mac shall not read its events again.")
// two refreshes, same updated_at → one events request
@Test("@spec CLOUD-1.18: While one cloud connection is unresponsive, the Mac shall keep refreshing the others.")
@Test("@spec CLOUD-1.19: If AWS sign-in has expired during background discovery, then the Mac shall report it without starting a browser sign-in.")
// FakeCLIExecutor: export-credentials fails → no invocation contains login; failures[id] set
```

Also assert the saved file contains neither the fixture workspace ID nor the profile name.

- [ ] **Step 2: Run** `scripts/swiftpm test --filter CloudAgentStoreTests`. Expected: compile failure.
- [ ] **Step 3: Implement.**
  - One `Task` per connection, tagged with a generation `UUID`; drop any result whose generation has changed. Do not poll a connection whose source is nil.
  - First refresh and then one every 10 minutes is a full scan. Other refreshes pass visible known IDs missing from the first page.
  - Fetch phases only for visible records whose `updatedAt` changed, at most 4 at a time. Read only the 3 newest runs of a schedule plus any already waiting for approval. If a phase read fails, keep the old phase and retry next poll.
  - Save to `AppState.defaultDirectory/cloud-agents.json`, atomically, off the main actor, coalesced to one write per second.
  - Failure text is the thrown error's `localizedDescription`.
  - Discovery signs with the existing `CloudAWSSigner`, never `checkAWSProfile`. Pass it a `CLIExecutor` for the test if it does not already accept one.
  - In `GrafttyApp`, feed `CloudLibrary.shared.$connections` into `update` and app activation into `setActive`. Do not poll in test hosts.
- [ ] **Step 4: Run** the filter. Expected: PASS.
- [ ] **Step 5: Commit** `Keep cloud agents current in the background`.

---

### Task 4: Rows and status

**Files:**
- Create: `Sources/GrafttyKit/CloudAgents/CloudAgentRows.swift`
- Modify: `Sources/GrafttyProtocol/CloudAgentInfo.swift`, `Sources/GrafttyProtocol/WorktreePanes.swift`, `Sources/GrafttyCommandUI/SidebarRowStatus.swift`, `Sources/GrafttyCommandUI/PinnedTile.swift`
- Test: `Tests/GrafttyKitTests/Apple/CloudAgentRowsTests.swift`, `Tests/GrafttyCommandUITests/CloudAgentStatusTests.swift`, existing wire-fixture test

**Interfaces:**
- Consumes: `CloudAgentRecord`, `GitRepositoryOrigin.parse(_:)?.identityKey`
- Produces:

```swift
public struct CloudAgentInfo: Codable, Sendable, Hashable {
    public var provider: String; public var phase: CloudAgentPhase; public var nextRun: Date?; public var isPaused: Bool; public var problem: String?
}
// WorktreePanes: public var cloud: CloudAgentInfo?   (optional key `cloud`, kept by with(...))
public struct CloudAgentSidebarInputs: Sendable, Equatable {
    public var rows: [WorktreePanes]; public var projects: [SidebarProject]
    public var unavailableProjects: Set<String>
}
extension CloudAgentStore {
    public func sidebarInputs(connections: [CloudConnection], knownOrigins: Set<String>) -> CloudAgentSidebarInputs
    public func record(forRow rowID: String) -> CloudAgentRecord?    // rowID is MergedWorktreeList.identity
}
```

- [ ] **Step 1: Write the failing tests.**

```swift
@Test("@spec CLOUD-1.20: When a cloud agent uses a repository open in Graftty, the Mac shall list it in that project.")
// git@ and https forms match; the first matching repository of several wins; SidebarMergedRows.make yields one project
@Test("@spec CLOUD-1.21: If a cloud agent has no repository open in Graftty, then the Mac shall list it in a group named after its connection.")
@Test("@spec CLOUD-1.22: When two connections reach the same cloud session, the Mac shall list it once.")
// connections differ only by UUID; identity equal; deduplicated count 1
@Test("@spec CLOUD-1.23: While a cloud connection is unavailable, the Mac shall keep its rows visible and mark them not connected.")
@Test("@spec CLOUD-1.24: The sidebar shall show whether a cloud agent is working, needs the user, has finished or runs next.", arguments: [...])
// .working → .working("Working"); .needsApproval → .notification("Waiting for your approval", paneID: nil)
// .budgetReached → .notification("Reached its spending limit", paneID: nil); problem → .notification(problem, paneID: nil)
// .finished → .whereWeAre("Finished", isUnread: false); .finished + nextRun → "Next run Thu 2:00 AM" in the user's locale
// isPaused → "Schedule paused"; .ended → "Ended"
```

Tile state: working → `.working`, anything that notifies → `.waiting`, unavailable → `.asleep`, otherwise `.idle`. A `WorktreePanes` without the `cloud` key decodes to nil.

- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'CloudAgentRowsTests|CloudAgentStatusTests'`. Expected: compile failure.
- [ ] **Step 3: Implement.** Row fields:

| Field | Value |
|---|---|
| host ID | `cloud-` + first 16 hex digits of SHA-256 over `platform\nregion\nworkspace`; direct API connections hash `Claude API` alone |
| `origin` | host ID, label = connection name, `relayDepth` 0 |
| `path` | `graftty-cloud://<host ID>/<record ID>`; never passed to file or Git code |
| `sidebar.id` | `<host ID>:<record ID>`, so identity does not depend on the connection |
| project ID | matched: `<host ID>:<origin key>` with `originKey` set; group: `<host ID>:<connection UUID>` with no `originKey` |
| `displayBranch` | empty |
| `state` | `.running` |
| `sidebar.activityTime`, `isPinned` | from the record |

  Resolve status from `worktree.cloud` before any pane or agent state, in both `SidebarRowStatus.resolve` and `PinnedTileState.resolve`. Sort by priority: `problem`, `needsApproval`, `budgetReached`, `isPaused`, then phase.
- [ ] **Step 4: Run** the filter plus the `WorktreePanes` wire-fixture test, adding `cloud` to its fixture. Expected: PASS.
- [ ] **Step 5: Commit** `Describe cloud agents as worktree rows`.

---

### Task 5: Show, pin, rename and hide rows in the sidebar

**Files:**
- Create: `Sources/Graftty/Views/HostedWorktreeRow.swift` (row and tile shared by paired hosts and cloud agents), `Sources/Graftty/Views/CloudAgents/CloudAgentSidebarRow.swift` (cloud values and actions only)
- Modify: `Sources/Graftty/Views/RemoteMacsSection.swift` (use the shared row and tile), `Sources/Graftty/Views/SidebarView.swift` (`projects`, `ProjectionInputs`, `makeMerged`, `refreshNavigation`, `openMergedRow`, `mergedRow`, `pinnedTile`), `Sources/Graftty/Views/CloudAgents/CloudAgentSheet.swift` (`defaultsForm`)
- Test: `Tests/GrafttyTests/Views/CloudAgentSidebarTests.swift`

**Interfaces:**
- Consumes: `CloudAgentStore.shared`, `CloudAgentSidebarInputs`
- Produces: `HostedWorktreeRow` and `HostedWorktreeTile`, which take a `SidebarWorktreeContext`, presentation values and a `HostedWorktreeActions` value of closures (open, open pane, open agent, load agent preview, clear attention, remove, menu); `enum SidebarRowOwner`; `SidebarView.onSelectCloudAgent: (String) -> Void` and `selectedCloudAgentID: String?` (both `MergedWorktreeList.identity` values); `CloudAgentMenu.items(for: CloudAgentRecord) -> [CloudAgentMenu.Item]`

- [ ] **Step 1: Extract the shared row and tile, with no behavior change.** Run `scripts/swiftpm test --filter 'RemoteMacsSidebarTests|SidebarRemoteScrollTests|FailedLaunchNeedsYouTests'` first and record the pass counts. Move the drawing in `remoteWorktreeBlock` and `remoteTile` to `HostedWorktreeRow` and `HostedWorktreeTile`. `RemoteMacsSection` keeps connection checks, drag payloads and the paired-host menu, and passes them in. Run the same filter again. Expected: the same tests pass, with no assertion edited. Commit `Share hosted worktree rows and tiles`.
- [ ] **Step 2: Write the failing tests.**

```swift
@Test("@spec CLOUD-1.25: The sidebar shall list cloud agents with local and paired worktrees, ordered by activity and pin.")
// SidebarMergedRows from local + cloud inputs → pinned schedule in the pinned list, session in the temporary list
@Test("@spec CLOUD-1.26: When a cloud agent needs approval, the sidebar shall list it in Needs you.")
// WorktreeActivitySections places the row in needsYou
@Test("@spec CLOUD-1.27: The menu for a cloud agent shall offer only actions that work without local files.")
// session: [.pin, .rename, .copySessionID, .hide]; pinned: .unpin replaces .pin
@Test("@spec CLOUD-1.28: While an agent is unchecked in connection settings, the sidebar shall omit its cloud agents.")
```

- [ ] **Step 3: Run** `scripts/swiftpm test --filter CloudAgentSidebarTests`. Expected: compile failure.
- [ ] **Step 4: Implement** with the shared row and tile.
  - Observe the store in `SidebarView`. `projects` becomes `iconStore.projects + cloud.projects`; pass cloud rows through `remoteRows`. Add the cloud inputs to `ProjectionInputs` so the cache invalidates. `knownOrigins` comes from `iconStore.projects.compactMap(\.originKey)`.
  - A project in `unavailableProjects` maps to `.wakeable`, not `.offline`, because offline rows are hidden.
  - Include cloud rows and projects in `navigation.reconcile`.
  - Replace the owner `if/else` chains in `openMergedRow`, `mergedRow` and `pinnedTile` with a switch over `SidebarRowOwner`, resolving cloud before paired Macs. Cloud rows and tiles accept no drag or drop in this plan.
  - Copy: menu items **Pin Agent**, **Unpin Agent**, **Rename…**, **Copy Session ID**, **Hide**. A schedule's session ID is its newest run's; omit the item when there are none.
  - Connection settings gain **Show in worktree list**: one checkbox per agent, on by default; the connection's failure text when set; and **Hidden** rows from `hiddenRows(connectionID:)`, each with a **Show** button.
- [ ] **Step 5: Run** `scripts/swiftpm test --filter 'CloudAgentSidebarTests|SidebarMergedRowsTests|RemoteMacsSidebarTests|SidebarRemoteScrollTests|FailedLaunchNeedsYouTests'`. Expected: PASS.
- [ ] **Step 6: Commit** `List cloud agents in the sidebar`.

---

### Task 6: One conversation across runs

**Files:**
- Create: `Sources/GrafttyKit/CloudAgents/CloudAgentTimeline.swift`
- Modify: `Sources/GrafttyKit/CloudAgents/CloudChat.swift`, `Sources/GrafttyKit/CloudAgents/CloudLibrary.swift`
- Test: `Tests/GrafttyKitTests/Apple/CloudAgentTimelineTests.swift`

**Interfaces:**
- Consumes: `CloudClient.events(_:after:)`, `CloudClient.send(_:to:)`, `CloudAgentRecord.runs`
- Produces:

```swift
actor CloudAgentTimeline {
    init(runs: @escaping @Sendable () async -> [CloudAgentSession],
         read: @escaping @Sendable (_ session: String, _ after: String?) async throws -> [[String: Any]],
         send: @escaping @Sendable (_ event: [String: Any], _ session: String) async throws -> Void)
    func events() async throws -> [[String: Any]]       // new events, in conversation order
    func send(_ event: [String: Any]) async throws
}
extension CloudLibrary { public func chat(rowID: String) -> AgentChatConnection }
```

- [ ] **Step 1: Write the failing tests.**

```swift
@Test("@spec CLOUD-1.29: When opening a schedule's chat, the Mac shall show its runs as one conversation, oldest first, with a divider at each run.")
// runs newest first [B, A] → [divider A, A events, divider B, B events]
@Test("@spec CLOUD-1.30: When a new run starts while its chat is open, the conversation shall continue with that run.")
// A terminates, B appears → no .ended event; divider B follows
@Test("@spec CLOUD-1.31: When the user answers an approval, the Mac shall send the answer to the run that asked.")
// A waits, B is newer, B goes idle → A's request stays open; the answer posts to A
@Test("@spec CLOUD-1.32: When the user messages a schedule, the Mac shall send it to the newest run and never start a run.")
// posts to B only; no deployments/*/run request
@Test("@spec CLOUD-1.33: If a schedule has not run yet, then its chat shall say when it first runs and refuse messages.")
```

- [ ] **Step 2: Run** `scripts/swiftpm test --filter CloudAgentTimelineTests`. Expected: compile failure.
- [ ] **Step 3: Implement.**
  - Load the 10 newest runs. If older ones exist, begin with the notice "Earlier runs are in Claude Console."
  - Keep a cursor per run. After loading, poll the newest run and any run that is running or has an open request.
  - Tag every event with `graftty_run`. The divider is `{"id": "run-<session>", "type": "graftty.run_started", "created_at": …}`, which `CloudHistory` renders as a `.notice` holding the localized date and time.
  - Change `CloudHistory.pending` to `[request ID: run]`; idle, interrupt and terminated events resolve only their own run's requests. Untagged events share one run, so single sessions behave as before.
  - Only the newest run's status sets `running` and the six-hour warning. `terminated` in a timeline ends that run, not the chat.
  - `chat(rowID:)` uses `CloudChat` directly for `.session` and through a timeline for `.deployment`. It keeps one chat per row, stops it when the connection goes away, and calls `CloudAgentStore.shared.adopt` after the first accepted message. Previews resolve against the run that produced the item.
- [ ] **Step 4: Run** `scripts/swiftpm test --filter 'CloudAgentTimelineTests|CloudAgentTests|CloudPreviewTests|CloudTeamTests'`. Expected: PASS.
- [ ] **Step 5: Commit** `Join scheduled runs into one conversation`.

---

### Task 7: Open a cloud row

**Files:**
- Create: `Sources/Graftty/Views/CloudAgents/CloudAgentView.swift`
- Modify: `Sources/Graftty/Views/MainWindow.swift` (selection, detail branch, `breadcrumbBar`), `Sources/Graftty/Views/CloudAgents/CloudLaunchForm.swift` (share the preview loader)
- Test: `Tests/GrafttyTests/Views/CloudAgentSelectionTests.swift`
- Docs: `docs/agents.md`

**Interfaces:**
- Consumes: `CloudLibrary.chat(rowID:)`, `CloudAgentStore.record(forRow:)`, Task 5's callbacks
- Produces: `struct CloudAgentSelection { private(set) var rowID: String?; mutating func select(_:); mutating func clear(); mutating func reconcile(rowIDs: Set<String>) }`

- [ ] **Step 1: Write the failing tests.**

```swift
@Test("@spec CLOUD-1.34: When the user selects a cloud agent, the Mac shall show its chat and clear any local or paired selection.")
@Test("@spec CLOUD-1.35: When the user selects a local or paired worktree, the Mac shall clear the cloud selection.")
@Test("@spec CLOUD-1.36: If the selected cloud agent is hidden or its connection is removed, then the Mac shall clear the selection.")
```

- [ ] **Step 2: Run** `scripts/swiftpm test --filter CloudAgentSelectionTests`. Expected: compile failure.
- [ ] **Step 3: Implement.**
  - The cloud branch comes first in the detail area. Clear it in `showLocalWorktree(_:)` when given a worktree, and in the paired-Mac selection paths. Selecting a cloud row calls `showLocalWorktree(nil)` and clears the paired selection.
  - `CloudAgentView` hosts `AgentChatView` with `showTerminal: nil`, keyed by row ID, and a **Session** menu: **Session Files…**, **Interrupt**, **Copy Session ID**. Both actions use the newest run.
  - Move the preview-loading task from `CloudChatPanel` into a shared modifier used by both views.
  - The breadcrumb shows project, row name and connection name, with no branch, PR or ports. Cloud rows are not in Back/Forward history yet.
  - Document finding, hiding and pinning cloud agents, and how schedules appear.
- [ ] **Step 4: Run** `scripts/swiftpm test --filter 'Cloud|SidebarMergedRows|RemoteMacsSidebar'`, then `scripts/swiftpm build`. Expected: PASS and a clean build.
- [ ] **Step 5: Commit** `Open cloud agents from the sidebar`.

---

### Task 8: Check it for real and open the PR

- [ ] **Step 1:** Run `scripts/generate-specs.py --check` and `scripts/check-linux-test-allowlist.py`. Expected: exit 0.
- [ ] **Step 2:** Launch an isolated dev instance against a local HTTP fixture injected through the store's `source` parameter. Confirm a session, a pinned schedule, an approval and a failed connection each look right in light and dark themes.
- [ ] **Step 3:** With the user's go-ahead, and only then, connect their AWS workspace in that instance. Confirm the running agent appears and that no request other than `GET` was sent before they typed a message.
- [ ] **Step 4:** Run `/code-review xhigh --fix`, rerun Task 7's tests, commit and push.
- [ ] **Step 5:** Open a draft PR and confirm CI, including the iOS job, which compiles the shared row changes.
