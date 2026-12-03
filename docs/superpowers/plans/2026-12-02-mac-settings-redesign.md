# Mac Settings Redesign Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Regroup the Mac Settings window into General, Devices, Agents and Advanced, with both halves of pairing and a new Remove for saved hosts in Devices.

**Architecture:** The Settings scene keeps its `TabView`. Host removal is a new method on `RemoteMacsModel`. The Add Remote Mac, Linux setup and Update Runner sheets move out of `MainWindow` into one shared view modifier driven by a small controller, so the main window and Settings present the same sheets. Pane logic that needs tests is extracted as static functions, the pattern `PairedDevicesSection.performRemove` already uses.

**Tech Stack:** Swift 6, SwiftUI (macOS), Swift Testing. Build and test only through `scripts/swiftpm`.

**Spec:** `docs/superpowers/specs/2026-12-02-mac-settings-redesign-design.md`

## Global Constraints

- macOS app only. Do not touch `Sources/GrafttyMobileKit` or `Apps/`.
- No preference key or stored value changes. No protocol or invite-format changes.
- The sidebar's Manage Remote Hosts button and `RemoteMacConnectionsPopover` keep every control and behavior they have today.
- Controls keep their existing copy unless a task says otherwise. Buttons say "Invite", not "Tailcat Invite".
- Every new behavior gets an `@spec` in a Swift Testing title, written RED first. No literal quote characters in `@spec` titles. A spec ID appears in one behavioral location only.
- Never edit `SPECS.md` by hand; run `scripts/generate-specs.py` and commit the result with the change that caused it.
- Run tests with `scripts/swiftpm test --filter <Suite>`; confirm the named test's own pass line, not the exit code. Run a RED test that could hang in the background with a short timeout. Never `pkill` `swift-test`.
- Tests that need AppKit already live in `Tests/GrafttyTests` (macOS only); keep new ones there.

## Review Focus

1. **Remove while a connect attempt is in flight:** the host must not reappear, reconnect, or regain a `.connected`/`.connecting` state afterwards. (Task 1)
2. **Remove a host whose trust pin is already gone:** removal still succeeds and the row disappears. (Task 1)
3. **Remove a host selected in an open main window:** the window returns to local content and the stale selection is cleared, including for a window opened later. (Task 2)
4. **Settings open with no main window (LAYOUT-5.1):** Paste Invite…, Add Remote Runner… and Update Runner… still present and complete. (Task 3, manual check in Task 6)
5. **Copy Invite before the Tailcat host is ready or after it failed to start:** nothing is copied and the reason is shown. (Task 5)

## File Structure

| File | Responsibility |
|---|---|
| `Sources/Graftty/Remote/MacToMac/RemoteMacsModel.swift` (modify) | `removeSavedHost` |
| `Sources/Graftty/Views/RemoteWorktreeViewerController.swift` (modify) | clear a selection whose host is no longer saved |
| `Sources/Graftty/Views/RemoteHostSheets.swift` (create) | `RemoteHostSheetController` + `.remoteHostSheets(...)` modifier |
| `Sources/Graftty/Views/MainWindow.swift` (modify) | use the shared sheets; delete its private copies |
| `Sources/Graftty/Views/Settings/GeneralSettingsPane.swift` (rename from `Views/SettingsView.swift`) | sectioned General |
| `Sources/Graftty/Views/Settings/AdvancedSettingsPane.swift` (create) | Web Access + Maintenance |
| `Sources/Graftty/Web/WebSettingsPane.swift` (modify → `WebAccessSection`) | the Web Access section only |
| `Sources/Graftty/Views/Settings/AgentsSettingsPane.swift` (rename from `AgentTeamsSettingsPane.swift`) | Agents, with a Team events section |
| `Sources/Graftty/Views/Settings/DevicesSettingsPane.swift` (create) | Pair, inbound list, outbound list |
| `Sources/Graftty/Views/Settings/SavedHostsSection.swift` (create) | outbound list rows, Remove confirmation |
| `Sources/Graftty/Web/PairedDevicesSection.swift` (modify) | inbound list only; invite button moves out |
| `Sources/Graftty/GrafttyApp.swift` (modify) | four tabs |

---

### Task 1: Remove a saved host from the model

**Files:**
- Modify: `Sources/Graftty/Remote/MacToMac/RemoteMacsModel.swift`
- Test: `Tests/GrafttyTests/RemoteMacsModelTests.swift` (new suite `SavedHostRemovalTests` in the same file, reusing its store/registry helpers)

**Interfaces:**
- Produces:
  - `RemoteMacsModel.init(..., clearTailcatEndpoint: @escaping @Sendable (RemoteIdentityFingerprint) throws -> Void = { try TailcatCredentials.saveEndpoint(nil, for: $0) })` — new trailing parameter.
  - `func removeSavedHost(_ remote: RemoteMac) async throws` on `RemoteMacsModel` (`@MainActor`).

Required order inside `removeSavedHost`: `disconnect(identity:)`; remove the pin from `maintenancePins` unless another saved record has the same `id` (treat `PinnedHostStore.Error.notFound` as success, rethrow anything else); `try? clearTailcatEndpoint(remote.fingerprint)`; `hostSnapshotCache.remove(hostID:)` and drop the in-memory snapshot unless another record shares the `id`; `store.delete(id:fingerprint:)` (rethrow); then `await loadSavedRemotes()` and clear `connectionStates`, `paneFeedFailures` for the identity. A throw leaves the record saved.

- [ ] **Step 1: Write the failing tests**

```swift
@Suite("Saved host removal") @MainActor
struct SavedHostRemovalTests {
    @Test("@spec REMOTE-33.44: When the user removes a saved host, the application shall disconnect it and delete its saved record, trust pin, saved Tailcat endpoint and cached snapshot.")
    func removesEverything() async throws {
        // seed one RemoteMac + matching pin + snapshot; spy clearTailcatEndpoint
        try await model.removeSavedHost(remote)
        #expect(model.savedRemoteMacs.isEmpty)
        #expect(try pins.get(id: remote.id) == nil)
        #expect(clearedFingerprints.value == [remote.fingerprint])
        #expect(cache.load(hostID: remote.id) == nil)
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) == .offline)
    }

    @Test("@spec REMOTE-33.45: If deleting a saved host's trust pin or saved record fails, then the application shall keep the host saved and report the error.")
    func failedPinRemovalKeepsRecord() async throws {
        // pins directory made unwritable (or a PinnedHostStore over a file path that is a directory)
        await #expect(throws: (any Error).self) { try await model.removeSavedHost(remote) }
        #expect(model.savedRemoteMacs.map(\.id) == [remote.id])
    }

    @Test("@spec REMOTE-33.46: While another saved host record has the same device ID, removing one record shall keep the shared trust pin.")
    func sharedPinSurvives() async throws {
        // two records, same id, different fingerprints, one pin
        try await model.removeSavedHost(first)
        #expect(try pins.get(id: first.id) != nil)
        #expect(model.savedRemoteMacs == [second])
    }

    @Test func missingPinStillRemoves() async throws {      // Review Focus 2
        try await model.removeSavedHost(remote)             // no pin seeded
        #expect(model.savedRemoteMacs.isEmpty)
    }

    @Test func removalDuringConnectDoesNotResurrect() async throws {   // Review Focus 1
        // registry factory suspends until released; start model.connect(to:) in a Task
        try await model.removeSavedHost(remote)
        release(); _ = try? await connectTask.value
        #expect(model.savedRemoteMacs.isEmpty)
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) == .offline)
    }
}
```

- [ ] **Step 2: Run to verify RED**

Run: `scripts/swiftpm test --filter SavedHostRemovalTests`
Expected: compile failure, `removeSavedHost` not found.

- [ ] **Step 3: Implement `removeSavedHost` and the `clearTailcatEndpoint` parameter** as specified above. If `removalDuringConnectDoesNotResurrect` shows `performConnect` writing state for an identity that is no longer saved, guard those writes on `savedRemoteMacs.contains`.

- [ ] **Step 4: Run to verify GREEN**

Run: `scripts/swiftpm test --filter SavedHostRemovalTests` then `scripts/swiftpm test --filter RemoteMacsModelTests`
Expected: each of the five tests prints its own `passed` line; the existing suite still passes.

- [ ] **Step 5: Regenerate specs and commit**

```bash
scripts/generate-specs.py
git add -A && git commit -m "Remove a saved remote host from the Mac (REMOTE-33.44–33.46)"
```

---

### Task 2: Clear a window's selection when its host is removed

**Files:**
- Modify: `Sources/Graftty/Views/RemoteWorktreeViewerController.swift` (near `selectedRemoteMac`, ~line 255)
- Modify: `Sources/Graftty/Views/MainWindow.swift` (only if a persisted remote selection is restored there)
- Test: the existing test file covering `RemoteWorktreeViewerController` (find with `grep -rl RemoteWorktreeViewerController Tests/GrafttyTests`)

**Interfaces:**
- Consumes: `RemoteMacsModel.removeSavedHost(_:)`.
- Produces: no new API. The controller observes `model.$savedRemoteMacs` and, when `selectedRemoteIdentity` matches no saved host, clears `selectedRemoteIdentity`, `selectedRemoteWorktreePath` and any terminal slots for that identity through the same path a user-initiated deselect uses.

- [ ] **Step 1: Write the failing test**

```swift
@Test("@spec REMOTE-33.47: When the saved host a window is showing is removed, the application shall clear that window's remote selection and return it to local content.")
func removedHostClearsSelection() async throws {
    // controller with model holding `remote`; select remote + a worktree path
    try await model.removeSavedHost(remote)
    #expect(controller.selectedRemoteIdentity == nil)
    #expect(controller.selectedRemoteWorktreePath == nil)
}
```

- [ ] **Step 2: Run to verify RED** — `scripts/swiftpm test --filter removedHostClearsSelection`; expected: fails on the first `#expect` (identity still set).

- [ ] **Step 3: Implement** the observation. If any persisted per-window state restores a remote selection on launch, drop it there too when the host is not saved.

- [ ] **Step 4: Run to verify GREEN**, then the controller's whole suite.

- [ ] **Step 5: Regenerate specs and commit** — `"Return a window to local content when its remote host is removed (REMOTE-33.47)"`.

---

### Task 3: Share the remote-host sheets between the main window and Settings

**Files:**
- Create: `Sources/Graftty/Views/RemoteHostSheets.swift`
- Modify: `Sources/Graftty/Views/MainWindow.swift` (state at ~49–51, sheets at ~333–363, `presentLinuxHostSetup`/`completeLinuxHostSetup` at ~1267–1305, popover callbacks at ~191–197)
- Test: `Tests/GrafttyTests/RemoteHostSheetControllerTests.swift`

**Interfaces:**
- Produces:

```swift
@MainActor final class RemoteHostSheetController: ObservableObject {
    @Published var isShowingAddRemoteMac = false
    @Published var linuxSetupClient: LinuxHostTrustRequest?      // non-nil presents the setup sheet
    @Published var pendingMaintenance: LinuxHostMaintenanceRequest?
    @Published var setupError: String?                           // shown as an alert by the modifier

    init(model: RemoteMacsModel,
         makeSetupClient: @escaping @MainActor () throws -> LinuxHostTrustRequest = RemoteHostSheetController.defaultSetupClient)
    func presentAddRemoteMac()
    func presentLinuxHostSetup()            // on throw: sets setupError, presents nothing
    func presentMaintenance(for remote: RemoteMac)   // no-op when model.maintenanceHost(for:) is nil
    func completeLinuxHostSetup(_ result: LinuxHostSetupResult) async throws   // body moved verbatim from MainWindow
}

extension View {
    func remoteHostSheets(_ controller: RemoteHostSheetController,
                          model: RemoteMacsModel,
                          localRepos: @escaping () -> [RepoEntry]) -> some View
}
```

`localRepos` supplies what `MainWindow` passes today as `appState.repos`; use the real element type of `AppState.repos`. The modifier owns the three `.sheet`s currently in `MainWindow` and replaces the `NSAlert.runModal()` in `presentLinuxHostSetup` with a SwiftUI `.alert` bound to `setupError` (title "Could not prepare remote runner setup").

- [ ] **Step 1: Write the failing tests**

```swift
@Suite("Remote host sheets") @MainActor
struct RemoteHostSheetControllerTests {
    @Test func setupFailurePresentsNothing() {
        let c = RemoteHostSheetController(model: model, makeSetupClient: { throw CocoaError(.fileReadUnknown) })
        c.presentLinuxHostSetup()
        #expect(c.linuxSetupClient == nil)
        #expect(c.setupError != nil)
    }
    @Test func setupSuccessPresentsWithClient() {
        let c = RemoteHostSheetController(model: model, makeSetupClient: { client })
        c.presentLinuxHostSetup()
        #expect(c.linuxSetupClient == client)
    }
    @Test func maintenanceNeedsAMaintainableHost() {
        c.presentMaintenance(for: offlineRunner)
        #expect(c.pendingMaintenance == nil)
    }
}
```

- [ ] **Step 2: Run to verify RED** — `scripts/swiftpm test --filter RemoteHostSheetControllerTests`; expected: type not found.

- [ ] **Step 3: Create the controller and modifier; move the code out of `MainWindow`.** `MainWindow` gains `@StateObject private var hostSheets: RemoteHostSheetController`, applies `.remoteHostSheets(hostSheets, model: remoteMacsModel, localRepos: { appState.repos })`, and its popover callbacks call the controller. Delete the four `@State` properties, three sheets and two functions it replaces. No behavior change in the main window.

- [ ] **Step 4: Run to verify GREEN**, then `scripts/swiftpm test --filter RemoteMacs` and `scripts/swiftpm build`.

- [ ] **Step 5: Commit** — `"Share remote-host sheets between the main window and Settings"`.

---

### Task 4: Four tabs, sectioned General, Agents, Advanced

**Files:**
- Rename: `Sources/Graftty/Views/SettingsView.swift` → `Sources/Graftty/Views/Settings/GeneralSettingsPane.swift` (type `GeneralSettingsPane`)
- Rename: `Sources/Graftty/Views/Settings/AgentTeamsSettingsPane.swift` → `AgentsSettingsPane.swift` (type `AgentsSettingsPane`); `Tests/GrafttyTests/Settings/AgentTeamsSettingsPaneTests.swift` → `AgentsSettingsPaneTests.swift`
- Create: `Sources/Graftty/Views/Settings/AdvancedSettingsPane.swift`
- Modify: `Sources/Graftty/Web/WebSettingsPane.swift`, `Sources/Graftty/GrafttyApp.swift:422-444`
- Modify spec text: `Tests/GrafttyTests/Settings/AgentsSettingsPaneTests.swift` (TEAM-1.6, AGENT-6.46, AGENT-6.173, AGENT-6.178), `Tests/GrafttyTests/Specs/TeamTodo.swift` (TEAM-1.8), `Tests/GrafttyTests/Specs/ZmxTodo.swift` (ZMX-8.1), `Tests/GrafttyTests/Specs/IosTodo.swift` (IOS-2.4), and any other hit of `grep -rn "Agent Teams Settings\|Settings → General\|Web Access settings" Sources Tests`

**Interfaces:**
- Produces:
  - `GeneralSettingsPane(updaterController:editorPreference:)` — loses `idleSleepController` and `onRestartZMX`.
  - `WebAccessSection` — a `Section`-returning view built from today's `WebSettingsPane` body minus `PairedDevicesSection`; needs only the `WebServerController` environment object.
  - `AdvancedSettingsPane(onRestartZMX: () -> Void)`.
  - `AgentsSettingsPane(defaults:)`.
  - `enum SettingsTab: String, CaseIterable { case general, devices, agents, advanced }` with `title` ("General", "Devices", "Agents", "Advanced") and `systemImage` ("gear", "laptopcomputer.and.iphone", "person.2.fill", "gearshape.2").

General sections, in order, as real `Section` headers replacing the `Divider`s: **Worktrees** (auto-sleep toggle, stepper, caption), **Sidebar** (Show project rail, caption), **Editor** (existing controls and caption; drop the inline "Editor" headline), **Updates** (pre-release toggle, caption). Keep Mac awake and Restart ZMX leave this pane.

Agents: the routing matrix section and the per-event prompt section merge under one header **Team events**, keeping the prompt's Restore Graftty Default button, variable docs and footers.

Advanced: `WebAccessSection`, then a **Maintenance** section with Restart ZMX… and its caption.

In this task the Devices tab shows `PairedDevicesSection` unchanged inside a grouped `Form`, so the app stays usable; Task 5 replaces it.

- [ ] **Step 1: Write the failing test**

```swift
@Test("@spec REMOTE-33.48: The Mac Settings window shall present the tabs General, Devices, Agents and Advanced, in that order.")
func tabsAreInOrder() {
    #expect(SettingsTab.allCases.map(\.title) == ["General", "Devices", "Agents", "Advanced"])
}
```

- [ ] **Step 2: Run to verify RED** — `scripts/swiftpm test --filter tabsAreInOrder`; expected: `SettingsTab` not found.

- [ ] **Step 3: Implement** the renames, sections, `AdvancedSettingsPane`, and the `TabView` in `GrafttyApp` driven by `SettingsTab`.

- [ ] **Step 4: Update spec texts.** Replace "Agent Teams Settings pane" / "Agent Teams Settings" with "Agents Settings pane"; ZMX-8.1 "Settings → General pane" with "Settings → Advanced pane"; IOS-2.4 "Web Access settings" with "Advanced settings". Change nothing else in those sentences.

- [ ] **Step 5: Run to verify GREEN** — `scripts/swiftpm test --filter tabsAreInOrder`, `--filter AgentsSettingsPaneTests`, `--filter PairedDevicesSection`; each named test prints `passed`.

- [ ] **Step 6: Regenerate specs and commit** — `"Regroup Mac Settings into General, Devices, Agents and Advanced (REMOTE-33.48)"`.

---

### Task 5: The Devices pane

**Files:**
- Create: `Sources/Graftty/Views/Settings/DevicesSettingsPane.swift`, `Sources/Graftty/Views/Settings/SavedHostsSection.swift`
- Modify: `Sources/Graftty/Web/PairedDevicesSection.swift`, `Sources/Graftty/GrafttyApp.swift`, `Sources/Graftty/Views/AddRemoteMacSheet.swift:40`, `Sources/Graftty/Views/RemoteMacConnectionsPopover.swift` (make `statusColor` internal so both lists share it)
- Test: `Tests/GrafttyTests/Settings/DevicesSettingsPaneTests.swift`

**Interfaces:**
- Consumes: `RemoteMacsModel.removeSavedHost(_:)`, `RemoteHostSheetController`, `.remoteHostSheets(...)`.
- Produces:

```swift
struct DevicesSettingsPane: View {
    init(trustedPeerStore: TrustedPeerStore, sshConnectionRegistry: SSHConnectionRegistry,
         makeInvite: @escaping () throws -> String?,
         idleSleepController: IdleSleepController, remoteMacsModel: RemoteMacsModel,
         localRepos: @escaping () -> [RepoEntry])

    enum InviteCopyResult: Equatable { case copied(String), notReady, failed(String) }
    static func copyInvite(_ make: () throws -> String?) -> InviteCopyResult
    static let notReadyMessage = "Graftty is still getting ready to pair. Try again in a moment."
}

struct SavedHostsSection: View {      // "This Mac connects to"
    enum HostKind: Equatable { case mac, linuxRunner }
    static func kind(of remote: RemoteMac, trustedLinuxHosts: [RemoteDeviceID: PinnedHost]) -> HostKind
    static func removalConfirmation(label: String, kind: HostKind) -> (title: String, message: String)
}
```

Layout, top to bottom in one grouped `Form`:

1. **Pair** — row "Let a device connect to this Mac" / caption "Copy a one-time invite and paste it on the other device. Works from any network." / button **Copy Invite** (shows "Copied" for 3 s). Row "Connect this Mac to another host" / caption "Paste an invite from another Mac or a Linux runner." / button **Paste Invite…** → `hostSheets.presentAddRemoteMac()`. Invite errors render under the first row in red caption text.
2. **Can connect to this Mac** — `PairedDevicesSection` with its invite caption and button removed and its header changed; then the Keep Mac awake toggle, caption and error text moved from General.
3. **This Mac connects to** — per saved host: label; second line `<Mac | Linux runner> · ` plus the status dot and text `RemoteMacConnectionsPopover.machineRow` shows, including "Worktree feed unavailable"; **Update Runner…** when `model.maintenanceHost(for:) != nil`; **Remove** (borderless), disabled while that removal runs. Empty state "No remote hosts added yet." Final row with **Add Remote Runner…** → `hostSheets.presentLinuxHostSetup()`. No Connect or Retry button.

Remove confirmation (`.confirmationDialog`, destructive button "Remove"), exact copy:

- Title: `Remove <label>?`
- Mac: `Its terminals close on this Mac. <label> still trusts this Mac until you remove this Mac under Settings → Devices there.`
- Linux runner: `Its terminals close on this Mac. The runner keeps this Mac's key, and the saved setup details behind Update Runner… are forgotten. Adding the runner again with an invite does not bring Update Runner… back.`

A failed removal shows `Could not remove <label>: <error>` in red caption text under the list; the row stays.

`PairedDevicesSection` refreshes its peers on appear and on `NSWindow.didBecomeKeyNotification` for its own window.

`AddRemoteMacSheet` help text becomes: `Copy a one-time invite from Settings → Devices on another Mac, or from a Linux runner.`

- [ ] **Step 1: Write the failing tests**

```swift
@Suite("Devices settings pane")
struct DevicesSettingsPaneTests {
    @Test("@spec REMOTE-33.49: When the user asks for an invite before the Tailcat host is listening or after it failed to start, the application shall copy nothing and show the reason.")
    func inviteNotReadyOrFailed() {
        #expect(DevicesSettingsPane.copyInvite { nil } == .notReady)
        #expect(DevicesSettingsPane.copyInvite { throw TailcatMacHost.StartupFailure(message: "no device ID") } == .failed("no device ID"))
        #expect(DevicesSettingsPane.copyInvite { "graftty-invite-1:abc" } == .copied("graftty-invite-1:abc"))
    }

    @Test("@spec REMOTE-33.50: When the user removes a saved Mac, the confirmation shall say its terminals close here and that the other Mac still trusts this Mac until removed there.")
    func macConfirmation() {
        let c = SavedHostsSection.removalConfirmation(label: "Studio Mac", kind: .mac)
        #expect(c.title == "Remove Studio Mac?")
        #expect(c.message == "Its terminals close on this Mac. Studio Mac still trusts this Mac until you remove this Mac under Settings → Devices there.")
    }

    @Test("@spec REMOTE-33.51: When the user removes a saved Linux runner, the confirmation shall say the runner keeps this Mac's key and that Update Runner is lost even if the runner is added again.")
    func runnerConfirmation() {
        let c = SavedHostsSection.removalConfirmation(label: "build", kind: .linuxRunner)
        #expect(c.message.contains("The runner keeps this Mac's key"))
        #expect(c.message.contains("does not bring Update Runner… back"))
    }

    @Test func kindFollowsTheLinuxPin() {
        #expect(SavedHostsSection.kind(of: remote, trustedLinuxHosts: [remote.id: linuxPin]) == .linuxRunner)
        #expect(SavedHostsSection.kind(of: remote, trustedLinuxHosts: [:]) == .mac)
    }
}
```

- [ ] **Step 2: Run to verify RED** — `scripts/swiftpm test --filter DevicesSettingsPaneTests`; expected: types not found.

- [ ] **Step 3: Implement** the pane, the section, the `PairedDevicesSection` trim, and wire the Devices tab in `GrafttyApp` (pass `services.tailcatHost`'s invite closure exactly as `WebSettingsPane` receives it today, `services.idleSleepController`, `services.remoteMacsModel`, `{ appState.repos }`). Apply `.remoteHostSheets` to the pane with its own `@StateObject` controller. Delete `WebSettingsPane` if nothing else uses it.

- [ ] **Step 4: Run to verify GREEN** — `scripts/swiftpm test --filter DevicesSettingsPaneTests` and `--filter PairedDevicesSection`; each named test prints `passed`.

- [ ] **Step 5: Regenerate specs and commit** — `"Add the Devices settings pane with both halves of pairing (REMOTE-33.49–33.51)"`.

---

### Task 6: Docs, full suite, manual check

**Files:**
- Modify: `docs/remote-macs.md`, `docs/agents.md`, `docs/remote-runner.md`

- [ ] **Step 1: `docs/remote-macs.md`** — rewrite "Pair two Macs" for invites: on the Mac to reach, **Settings → Devices → Copy Invite**; on the Mac you work from, **Settings → Devices → Paste Invite…** (or the sidebar's Manage Remote Hosts → Add Remote Mac…). Remove every Bonjour, verification-code, port 8800 and LAN-listener statement. Replace "Settings → Web Access → Device Pairing" with "Settings → Devices". Add a short "Remove a host" paragraph matching the confirmation copy.
- [ ] **Step 2: `docs/agents.md`** — "Settings → Agent Teams" → "Settings → Agents" (three places). **`docs/remote-runner.md:145`** — "Settings → Device Pairing" → "Settings → Devices".
- [ ] **Step 3: Verify no stale names** — `grep -rn "Web Access →\|Settings → Agent Teams\|Device Pairing" docs README.md Sources` returns nothing.
- [ ] **Step 4: Full gate** — `scripts/swiftpm test` and `scripts/generate-specs.py --check`. Expected: no failures; `--check` exits 0.
- [ ] **Step 5: Manual check in the running app** (`scripts/swiftpm run Graftty` or the project's run recipe): each tab renders without clipping; every control from the design's "where every control lands" table is present exactly once; close all main windows, open Settings, and confirm Paste Invite… and Add Remote Runner… present on the Settings window. Report anything that could not be exercised.
- [ ] **Step 6: Commit** — `"Update docs for the Mac Settings redesign"`.
