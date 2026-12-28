# Open on This Device Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Links and files open on the device controlling the pane, with browser labels that name that device.

**Architecture:** The phone gets one entry point, `DeviceBrowserView`, that opens Safari through `LocalBrowserController` and starts host Chrome only when asked. The host addresses `graftty open` offers to a controlling Mac that declared support when it attached. That Mac polls for them and reuses its existing `openAgentLink` for localhost pages.

**Tech Stack:** Swift, SwiftUI, SFSafariViewController, NIOSSH, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-27-open-on-this-device-design.md`

## Global Constraints

- Labels: device name is `iPhone`, `iPad` or `This Mac`; host name falls back to `Host`. Actions are `Open on <name>`; the tab list is `Chrome on <host>`; tunneled pages show `localhost via <host>`.
- User-facing text never says Local or Remote for a browser.
- Host Chrome never starts without an explicit choice.
- iPhone and iPad use one link-opening path. Platform-neutral logic, messages and labels live in `GrafttyProtocol` or `GrafttyCommandUI` and are used by the Mac too.
- Only HTTP(S) links open. Offers expire after 15 minutes. Files stay limited to 20 MB.
- Every behavior test carries an `@spec`; no literal quotes in `@spec` titles. Update changed specs in place and run `scripts/generate-specs.py` in each task's commit.
- Run SwiftPM only through `scripts/swiftpm`, always with `--filter`. Run mobile tests on the simulator with `xcodebuild`, and confirm the named test's own passed line. New mobile test files must be added to the Xcode project.

## Review Focus

- A relay forwards a Mac's attach: the relay must not claim it can open links, or they vanish (Task 3).
- The pane changes hands between offer and poll: the old controller must not open it (Task 4).
- The connection drops after a link opens: the next poll must not open it again (Task 4).
- A sign-in link opens on the phone: host Chrome must receive no launch for it (Task 1).
- Chat link tapped when another device controls the pane: it still opens on the phone, without offering host Chrome (Task 2).

---

### Task 1: Phone opens offers and terminal links in Safari first

**Files:**
- Create: `Sources/GrafttyMobileKit/UI/DeviceBrowserView.swift`, `Sources/GrafttyMobileKit/UI/BrowserPlace.swift`
- Modify: `Sources/GrafttyMobileKit/UI/BrowserModeView.swift`, `ChromeTabViewer.swift`, `RemoteOpenButton.swift`, `Sources/GrafttyMobileKit/Session/LocalBrowserSession.swift`
- Test: `Tests/GrafttyMobileKitTests/UI/DeviceBrowserTests.swift`, plus existing `ChromeTabViewerTests`, `HostBrowserProxyTests`, `LocalBrowserSessionTests`, `RemoteAuthenticationOffersTests`

**Interfaces:**
- Produces: `struct BrowserPlace { init(device: String, host: String?); let device: String; let host: String; func openOn(_ name: String) -> String; var hostTabs: String; var tunneled: String }`
- Produces: `@Observable final class DeviceBrowserModel { enum Phase: Equatable { case device(URL), host(ChromeTabInitialLaunch?), failed(String) }; var phase: Phase; func openOnHost(); func openOnDevice(_ url: URL); func deviceFailed(_ message: String); func finish() }`
- Produces: `DeviceBrowserView`, taking `BrowserModeView`'s current parameters plus `place: BrowserPlace` and `canUseHost: Bool`

- [ ] **Step 1: Write failing tests** for `BrowserPlace`: `openOn("mini") == "Open on mini"`, `hostTabs == "Chrome on mini"`, `tunneled == "localhost via mini"`, and a blank host gives `Host`.
- [ ] **Step 2: Write failing tests** for `DeviceBrowserModel`: an offer starts in `.device(url)`; a failure gives `.failed` and never `.host`; `openOnHost()` gives `.host` with the original URL and offer ID; `finish()` from `.device` dismisses the sheet. Add a sign-in case asserting zero host Chrome channel opens before `openOnHost()`.
- [ ] **Step 3: Run them.** Expected: compile failure for the missing types.
- [ ] **Step 4: Implement.** `DeviceBrowserView` switches on `phase`. Safari's `activityItemsFor` returns an `Open on <host>` activity when `canUseHost`. `RemoteOpenButton` presents `.device` for offers and tapped links, `.host(nil)` for `Chrome on <host>`, and adds `Open on <host>` per offer in the Browser menu. Complete an authentication offer when Safari appears. The Chrome header picker reads `<device> | <host>`.
- [ ] **Step 5: Update** PORTS-5.37, CHROME-2.10, 2.14, 2.15, 4.1 and 4.5, and replace all Local/Remote text in errors.
- [ ] **Step 6: Run the mobile suites above.** Expected: PASS. Commit.

### Task 2: Long-press and Chat use the same path

**Files:**
- Modify: `Sources/GrafttyMobileKit/UI/MobileAgentLink.swift`, `Sources/GrafttyMobileKit/Terminal/SingleSessionView.swift`, `TerminalInputContainerView.swift`, `TerminalInputContainerView+SelectionMenu.swift`, `Sources/GrafttyMobileKit/UI/HostBrowserView.swift`
- Test: `TerminalPaneViewTests`, `HostBrowserProxyTests`, `DeviceBrowserTests`

**Interfaces:**
- Consumes: `DeviceBrowserView`, `BrowserPlace` from Task 1
- Produces: separate terminal callbacks `onOpenURL: (URL) -> Void` (device) and `onOpenURLOnHost: (URL) -> Void`; `enum AgentPageBrowser { case safari, isolated; init(link: AgentLink) }`

- [ ] **Step 1: Write failing tests:** Open Link on `http://localhost:3000/a?b=1` calls the device callback with the exact URL; `Open on mini` calls only the host callback; `AgentPageBrowser` is `.safari` for a direct link and `.isolated` for a relayed one; a busy port gives `.failed` and no Chrome launch; a Chat link without pane control has `canUseHost == false`.
- [ ] **Step 2: Run them.** Expected: FAIL.
- [ ] **Step 3: Implement.** Keep `AgentLink.resolve` as the check before opening. For `.safari`, lease the port against `link.listener` through `LocalBrowserController`. Remove the automatic `hostLaunch` fallback in `HostBrowserModel`.
- [ ] **Step 4: Update** IOS-11.13, PORTS-5.50, 5.55 and 5.57. Run the suites. Expected: PASS. Commit.

### Task 3: Host addresses offers to a controlling Mac

**Files:**
- Modify: `Sources/GrafttyProtocol/TerminalAttachRequest.swift`, `WebControlEnvelope.swift`, `DisplayOwnership.swift`; `Sources/GrafttyKit/SessionDisplayOwnershipStore.swift`, `Remote/TerminalAttachCoordinator.swift`, `Files/RemoteOpenStore.swift`, the file declaring `OpenResourceRouting`; `Sources/Graftty/App/SocketRequestRouter.swift`, `Remote/MacToMac/RemoteMacsModel.swift`, `Views/RemoteWorktreeViewerController.swift`
- Test: `Tests/GrafttyTests/Specs/OpenCLITests.swift`, existing ownership-store, attach and `RemoteOpenStore` tests

**Interfaces:**
- Produces: `TerminalAttachHello.opensLinks: Bool?` and the same optional field on `.hello`; `DisplayOwnershipSnapshot.ownerOpensLinks: Bool`; `OpenResourceRouting.Destination { case device(DisplayClientID), host }`
- Produces: `RemoteOpenOffer.opensOnArrival: Bool?` and `recipientDeviceID` semantics on the existing `browserOwnerDeviceID`, now also set for files

- [ ] **Step 1: Write failing tests:** phone owner gives `.device`; remote Mac with `opensLinks: true` gives `.device`; remote Mac without it, local Mac, no owner and no pane give `.host`; a visibility change keeps the flag; hellos and offers without the new fields decode; a relayed hello reaches the host with the flag cleared; a file offer lists only for its recipient.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'OpenCLITests|SessionDisplayOwnershipStore|RemoteOpenStore|TerminalAttach'`. Expected: FAIL.
- [ ] **Step 3: Implement.** Only the direct Mac viewer sends `opensLinks: true`.
- [ ] **Step 4: Update** IOS-12.8 and PORTS-5.38. Run the filter again. Expected: PASS. Commit.

### Task 4: The controlling Mac opens what it receives

**Files:**
- Create: `Sources/Graftty/Remote/MacToMac/RemoteOpenArrivals.swift`
- Modify: `Sources/Graftty/Terminal/RemoteTerminalSurfaceBackend.swift`, `Views/RemoteWorktreeViewerController.swift`, `Sources/GrafttyRemoteClient/Remote/LocalPortForward.swift`, `Remote/MacToMac/RemoteMacConnectionRegistry.swift`
- Test: `Tests/GrafttyTests/Remote/RemoteOpenArrivalsTests.swift`, existing `LocalPortForward` tests

**Interfaces:**
- Consumes: Task 3's offer fields, `ResourceOfferPolls`, `RemoteMacsModel.openAgentLink`, `FilePreviewFile`, `OpenResourceTarget`
- Produces: `@MainActor final class RemoteOpenArrivals { func receive(_ offers: [RemoteOpenOffer], controlling sessions: Set<String>, deviceID: RemoteDeviceID) -> [Action] }` with `enum Action: Equatable { case browser(URL), agentPage(URL, session: String), signIn(URL), file(RemoteOpenOffer) }`
- Produces: `LocalPortForward.start(transport:host:port:localPort: UInt16? = nil)`

- [ ] **Step 1: Write failing tests** for `receive`: a public URL gives `.browser`; localhost gives `.agentPage` with its session; a loopback `redirect_uri` gives `.signIn`; a file gives `.file`; a repeated ID, another device's offer, a pane not controlled and a `file:` URL give nothing. A session regained later still doesn't reopen an old ID.
- [ ] **Step 2: Write a failing test** that a fixed `localPort` binds exactly that port, and fails when it's occupied.
- [ ] **Step 3: Run** `scripts/swiftpm test --filter 'RemoteOpenArrivals|LocalPortForward'`. Expected: FAIL.
- [ ] **Step 4: Implement.** Poll every 3 seconds, only for worktrees where this Mac controls a pane. Sign-in sends `.authenticate`, forwards the callback port, then opens the URL. Files go through `FilePreviewFile` for quarantine and pass `OpenResourceTarget.prepare` before opening. Errors appear as an alert.
- [ ] **Step 5: Share.** Move `BrowserPlace` and link classification to a shared module, and use them for `RemoteOpenArrivals` and the phone. Remove any duplicate rules.
- [ ] **Step 6: Add specs** PORTS-5.65 onward. Run the filter again. Expected: PASS. Commit.

### Task 5: Help, skill text and full check

**Files:**
- Modify: `Sources/GrafttyCLI/Open.swift`, `Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty-open/SKILL.md`, any expected text in `AgentPluginInstallerTests`

- [ ] **Step 1:** State that links open on the device controlling the pane, and describe `Open on <host>`.
- [ ] **Step 2:** Run the plugin tests, all touched suites, `scripts/generate-specs.py --check` and the iOS build. Expected: PASS.
- [ ] **Step 3:** Try it in the simulator and an isolated dev instance: a localhost link from `graftty open`, a long-press and Chat.
- [ ] **Step 4:** Run `/code-review xhigh --fix`, commit, push, mark PR #1224 ready and confirm CI.
