# Local Pages Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Open a worktree's localhost page from another Mac, iPhone or iPad with one action, and have every port of that worktree work at its real address.

**Architecture:** The host gives a device one *page access* for one worktree. Each connection names that access, and the host finds the port among the worktree's live servers before it dials the exact address it found. The device opens the page in a window whose traffic all enters Graftty's proxy: Chrome with its own profile on a Mac, `WKWebView` on iPhone and iPad.

**Tech Stack:** Swift, SwiftNIO SSH `direct-tcpip` channels, Network.framework, WebKit, Chrome DevTools pipe, Swift Testing.

**Spec:** [docs/superpowers/specs/2027-01-01-local-pages-design.md](../specs/2027-01-01-local-pages-design.md)

## Global Constraints

- iOS 17 and macOS 14 are the minimum versions.
- Access covers that device, that worktree and every port the worktree's own programs listen on, while the page is open. It never covers a program outside the worktree.
- The host makes every access decision, for each connection. A device only names the access, the address and the port.
- An older app or host keeps its current behaviour. New requests are new enum cases, which an older host answers with `malformed-request`.
- A page reached through another Mac (a relay) keeps today's single-server page. The Mac's chip menu and the page view's ⋯ menu say "This page comes through <Mac>, so only port 3000 works. Connect directly to <host> to use its other ports."
- New requirements continue the `PORTS-5.x` numbering from `PORTS-5.123`. Run `scripts/generate-specs.py` and commit `SPECS.md` with each task.
- Do not change `Sources/GrafttyCommandUI/Conversation` or `Sources/GrafttyKit/Conversation`. Pull requests 3 to 5 touch files that #1283 changes, so they start after it merges. Pull request 2 can go first.
- Each test run uses `scripts/swiftpm test --filter <suite>`, one run at a time, with a time limit.

## Trial results that this plan relies on

A throwaway app used the repository's `BrowserProxy` with two fake worktrees that shared port numbers. Decoy servers on the device's own loopback recorded each request that arrived there. Simulators: iPhone and iPad on iOS 26.5, iPhone on iOS 27.0. Chrome ran the same address list.

| Address in the page | iPhone and iPad window | Mac window |
|---|---|---|
| `localhost`, `localhost.`, `app.localhost` | The worktree's port | The worktree's port |
| `127.0.0.1`, `127.1`, `2130706433`, `0x7f000001`, `[::1]`, `[::ffff:127.0.0.1]` | Blocked by a content rule, except the page's own address (Task 4.1) | The worktree's port |
| `127.0.0.2`, `0.0.0.0`, `0`, `[::]` | Blocked by the same rule | Refused by Graftty's proxy |
| A public name that resolves to 127.0.0.1 | Refused by Graftty's proxy | Refused by Graftty's proxy |

With `localhost`, these worked on a second port: fetch, POST with preflight, redirects, WebSocket, EventSource, iframe, worker, a 3 MB download, and HTTPS and WSS with a self-signed certificate that the app accepts. Two worktrees on one port number kept separate servers and cookies.

**Evidence.** All traffic to the proxy, with the content rule: one run on iPhone with iOS 27.0. The rule also passed on iOS 26.5 for fetch, WebSocket, worker, iframe and redirects to 127.0.0.1. Chrome: one headless run, where every spelling arrived at the proxy. No decoy received a request in these runs.

**Not tested, and checked before the code that needs it**

| Check | Where | If it fails |
|---|---|---|
| This plan's settings on iPad and on iOS 26.5 | Task 4.1, step 1 | Use today's single-port page on that version (Task 4.2) |
| A WebKit redirect rule can send a call from `127.0.0.1` to `localhost` | Task 4.1, step 3 | Keep the block |
| The page view can learn that the rule blocked a call | Task 4.1, step 3 | The ⋯ menu always says it |
| A page that returns from the background | Task 4.3 | Reload the page when it returns |
| A physical iPhone, and iOS 17 and 18 | Task 4.2 checks at run time | Single-port page, and the window says so |

**Limits**
- `WKWebView` has no service workers. A page that only adds offline support with one still loads. A page that needs one fails in its own way, because Graftty can't detect it. The release notes name the Mac window and "Open in Safari" as the way out.

## Decisions

**How a connection names its access.** The `direct-tcpip` target host is `page:<access UUID>:<host>`. `BrowserDestination` rejects that form, so an older host refuses it. The device sends it only after a host returned an access.

**What the host checks, in order, for each connection:** the pairing is current and port forwarding is not off; the access belongs to that device and key; the port isn't one of Graftty's own browser ports; a live pane of that worktree owns a listener on the port; that server is the one this access saw first on the port, or its restart (`ListeningServer.isSameProcess` and `isRestart`). It then dials the listener's numeric address, never a name, and before any byte passes it checks that the same process still listens there. Approvals from sign-in, `graftty open` or Settings don't count toward a page access.

**Servers on all interfaces.** With "Ask through host", a Mac host asks once for each access, in Graftty. Only that Mac can answer. While the question is open, the page's window shows "Waiting for <Mac>. Choose Allow in Graftty there to open this page." with Cancel. It asks the host again every 2 seconds, and loads the page by itself after Allow. After Don't Allow it stops asking and shows "<Mac> didn’t allow this page." with Try Again, which asks the Mac once more. "Allow localhost" and runners connect to the loopback address without asking, as their pairing setting says.

**When access ends.** The device closes it with the window. It also ends when the device is unpaired, its port permission changes, or the worktree is removed, and after 24 hours without use. When an access ends, the host also closes its open connections. An open connection counts as use, so a page with one long WebSocket stays open. A reconnect doesn't end an access.

**Who can use the device's side.**
- Page view: the proxy needs a random username and password that only this page view has.
- Chrome can't send a SOCKS password. The proxy accepts a connection only if the process that owns the other end is the Chrome that Graftty started, or its child.
- A listener on a real port number can't tell who connects. So Graftty opens one only for a page whose own address is numeric, for that page's port alone, and closes it with the page. In the default browser, which has the same limit, the user chooses this, and only the worktree's ports are open.
- In every case, the host still allows only that worktree's servers.

**Public sites that a page uses.** Only loopback addresses go to the host. Everything else enters Graftty's proxy on the device and connects from the device, as it does now. So a host without internet access doesn't affect public sites, and a device without it fails them as any browser does. The proxy looks a name up once, refuses it if any result is loopback, link-local or unspecified, and connects to an address from that same result.

**Certificates.** Graftty never accepts an untrusted certificate silently. The page view shows the server's address and asks. A yes is stored for that worktree, server and certificate fingerprint, so a changed certificate asks again. It is deleted with the worktree's page data. In the Mac window, Chrome shows its own warning.

**Sign-ins.** Each worktree has its own browser data, keyed by host and the worktree's stable ID. Graftty deletes it when the worktree is gone from a complete list from its host, or the host is removed. A public sign-in link that returns to localhost keeps opening in Safari on iPhone and iPad, because some providers refuse embedded page views. A sign-in that starts in the worktree's page stays in the window.

**Mac window controls.** Chrome can't show Graftty's ⋯ menu. On a Mac, "Open in default browser", "Copy address" and the port list are in the port chip's menu. Messages for a page that can't load appear in the window, because the proxy answers with a page of its own. Messages about a page that is already open appear in the Graftty window.

**"Default browser" on iPhone and iPad** is Safari inside Graftty, as today, and the menu says "Open in Safari". iOS suspends Graftty soon after another app opens, which would stop the listeners.

## Review Focus

1. A page opens 40 connections at once. Each is checked, and the scans are shared, not queued one by one. (Task 1.2)
2. A server stops and another program outside the worktree takes its port between the check and the connection. The page must not reach it. (Task 1.3)
3. The worktree is removed and created again at the same path. Old sign-ins and old accesses must not return. (Tasks 1.2, 3.2, 4.1)
4. The phone locks or the Mac sleeps for an hour. The page continues after the reconnect. (Tasks 1.3, 4.3)
5. A server listens on `::1` only and the page uses `localhost`. (Task 1.2)

---

## Pull request 1: one access for each worktree (host)

Includes the design and this plan. No visible change until pull requests 3 and 4.

### Task 1.1: Protocol

**Files:** Modify `Sources/GrafttyProtocol/RemoteOpen.swift`, `Sources/GrafttyProtocol/PageAccess.swift`. Create `Sources/GrafttyProtocol/WorktreePageAccess.swift`, `Tests/GrafttyProtocolTests/WorktreePageAccessTests.swift`.

**Produces:**
```swift
public struct WorktreePageAccess: Codable, Sendable, Equatable {
    public let id: UUID
    public func target(host: String) -> String
    public static func parse(target: String) -> (access: UUID, host: String)?
}
// RemoteOpenRequest
case openPage(UInt16, host: String, reusing: UUID?)   // reusing: accept the server there now
case checkPage(access: UUID, port: UInt16, host: String)
case closePage(access: UUID)
// RemoteOpenResponse
case pageAccess(WorktreePageAccess)
public enum PageRefusal: String, Error, Sendable {
    case stopped, differentServer, outsideWorktree, needsHostApproval, declined, disabled, ended
}   // init?(_ response: WorktreeManagementResponse), response(port:)
```

- [ ] **Step 1: Write the failing tests**
`@spec PORTS-5.123: When a device opens a connection for a worktree page, the application shall name the page's access and the unchanged loopback address, in a form that an older host refuses.`

Also assert a JSON round trip for each new case, and that each `PageRefusal` survives `.error(code:)` both ways.
- [ ] **Step 2:** Run `--filter WorktreePageAccessTests`. Expected: doesn't compile, `WorktreePageAccess` is missing.
- [ ] **Step 3:** Implement the types above. Refusal codes are `page-` plus the raw value.
- [ ] **Step 4:** Run again. Expected: PASS. Regenerate `SPECS.md` and commit.

### Task 1.2: The host's accesses

**Files:** Create `Sources/GrafttyKit/Ports/WorktreePageAccessStore.swift`, `Tests/GrafttyKitTests/Ports/WorktreePageAccessStoreTests.swift`. Modify `Sources/GrafttyKit/Ports/PortScanner.swift` (share scans), `Sources/GrafttyKit/Remote/TrustedPeerStore.swift` (revoke).

**Consumes:** `ListeningServerReader`, `PortBinding.worktreePorts(from:requestedHost:)`, Task 1.1.

**Produces:**
```swift
public struct WorktreeListeners: Sendable {
    public struct Running: Sendable { public let worktreeID: UUID; public let bindings: [PortBinding] }
    public var find: @Sendable (_ worktree: String) async -> Running?   // nil: not running
    public var confirmNetworkServer: @Sendable (TrustedPeer, _ worktree: String) async -> Bool?   // nil: nobody answered
}
public final class WorktreePageAccessStore: Sendable {   // a lock, so that unpairing ends access before it returns
    public func open(worktree: String, port: UInt16, host: String, reusing: UUID?, by peer: TrustedPeer,
                     listeners: WorktreeListeners, now: Date) async -> Result<WorktreePageAccess, PageRefusal>
    public func connect(access: UUID, port: UInt16, host: String, by peer: TrustedPeer,
                        listeners: WorktreeListeners, now: Date) async -> Result<Connection, PageRefusal>
    public func attach(_ connection: Connection, now: Date, close: @escaping @Sendable () -> Void) async -> UUID?
    public func detach(_ id: UUID, from connection: Connection, now: Date)
    public func close(_ access: UUID, by device: RemoteDeviceID)
    public func removeWorktree(_ path: String)
    public func revoke(_ device: RemoteDeviceID)
}
```
`Connection` holds the numeric address to dial and the server to check again. `checkPage` uses `connect` and drops the result.
No connection waits for a person. The host asks, refuses with `needsHostApproval` while the question is open, and accepts the next try after Allow. After Don't Allow it refuses with `declined`.

- [ ] **Step 1: Write the failing tests**, with fake listeners and a fake `ListeningServerReader`:
```swift
@Test("@spec PORTS-5.124: While a device has access to a worktree's page, the host shall connect it to any port that the worktree's own programs listen on, including a port that started later, and to no other port.")
func coversOnlyTheWorktree() async   // 3000 and a later 3001 succeed; 5432 of another process == .failure(.outsideWorktree)
@Test("@spec PORTS-5.125: When a page connects, the host shall check the worktree and its server again and dial the address it found, whatever the device asked for.")
func dialsWhatItFound() async        // host "localhost", server on ::1 only -> BrowserDestination("::1", 3000)
@Test("@spec PORTS-5.126: If a different server of the worktree took over a port that the page used, then the host shall refuse the connection until the user opens it again.")
func replacedServerNeedsTheUser() async   // .differentServer, then open(reusing:) -> success; isRestart -> success
@Test("@spec PORTS-5.127: If a server also accepts connections from the network, then the host shall follow the device's port permission, and with Ask through host shall ask once for each page.")
func networkServersFollowThePermission() async   // ask: 1 confirmation for 2 ports; allowedLoopback: 0; refusal -> .declined
@Test("@spec PORTS-5.128: When a page closes, its device is unpaired, its port permission changes, its worktree is removed or 24 hours pass without use, the host shall end the page's access and close its open connections.")
func accessEnds() async              // each case -> .ended; at 23 h 59 min -> success; each case also closes an attached connection
@Test("@spec PORTS-5.149: While a page has an open connection to its worktree's server, the host shall keep the page's access.")
func openConnectionIsUse() async     // open for 30 h -> success; closed, then 24 h -> .ended
```
Further tests, without a spec: another device's or key's access is `.ended`; an active approval in `BrowserTunnelApprovalStore` for the same port doesn't help; a port in `ChromeDebugPortRegistry` is refused; 40 parallel `connect` calls cause at most 2 scans; a worktree recreated at the same path refuses the old access.
- [ ] **Step 2:** Run `--filter WorktreePageAccessStoreTests`. Expected: FAIL to compile.
- [ ] **Step 3:** Implement. An access holds the device ID, key fingerprint, worktree, last use, network confirmation and `[UInt16: ListeningServer]` per address family. Every `connect` needs a scan that started after the call; calls that wait together share the next scan. This is a new `PortScanner.freshBindings(for:)`.
- [ ] **Step 4:** Run again, plus `--filter PageAccessTests` and `--filter PortScanner`. Expected: PASS. Commit.

### Task 1.3: Connect it to SSH

**Files:** Modify `Sources/GrafttyHostAgent/SSH/SSHHostSessionConfiguration.swift`, `Sources/GrafttyHostAgent/SSH/AgentLinkStream.swift`, `Sources/Graftty/App/GrafttyApp+WebRTCHostChannels.swift`, `Sources/GrafttyKit/Host/HeadlessHostControl.swift`, `Sources/GrafttyRemoteClient/Remote/DirectSSHHostConnection.swift`, `Sources/GrafttyRemoteClient/Remote/LocalPortForward.swift`. Test: `Tests/GrafttyTests/Remote/SSH/WorktreePageLoopbackTests.swift`.

**Produces:**
```swift
// DirectSSHHostConnection
public func openPage(_ url: URL, in worktreeID: String, reusing: WorktreePageAccess?) async throws -> WorktreePageAccess?   // nil: older host
public func openPageTunnel(_ socket: NWConnection, access: WorktreePageAccess, host: String, port: Int, handshakeReply: Data) async throws   // throws PageRefusal
public func closePage(_ access: WorktreePageAccess) async
```

- [ ] **Step 1: Write the failing tests** over a real SSH loopback connection, as `DirectSSHLoopbackTests` does:
  - Two servers in one worktree: both ports answer through one access. A third server outside it throws `.outsideWorktree` and receives no connection.
  - After the client disconnects and reconnects, the same access works.
  - An open connection closes, on both sides, when the page closes, the device is unpaired, its port permission changes or the worktree is removed. Another page's connection stays open.
  - `@spec PORTS-5.129: If a host doesn't support worktree pages, then the application shall open the page the way it did before.` An older host (a mutator that answers `malformed-request`) gives `openPage == nil`.
  - Another program takes the port after the check and before the connection: no byte passes in either direction, and the page gets `.outsideWorktree`.
  - On a relayed stream, `openPage` is refused and the old request still works.
- [ ] **Step 2:** Run `--filter WorktreePageLoopbackTests`. Expected: FAIL to compile.
- [ ] **Step 3:** In the `.directTCPIP` branch, a target that `parse` accepts goes only through `WorktreePageAccessStore.connect`, and `SSHTCPBridge.connect` dials its result. The bridge starts to read only after `attach` succeeds, and the channel's close future calls `detach`. Every other target keeps the current path. `GrafttyApp` and `HeadlessHostControl` each supply `WorktreeListeners`. The Mac's `confirmNetworkServer` shows a sheet: "Let <device> open pages of <worktree>? A server there also accepts connections from your network." with Allow and Don't Allow. The runner has no such question.
- [ ] **Step 4:** Run the new suite, `DirectSSHLoopbackTests`, `PageAccessTests` and `BrowserTunnelAuthorizationTests`, one at a time. Expected: PASS. Commit.

## Pull request 2: `graftty open` and sign-ins on runners

### Task 2.1: `graftty open` checks the worktree

**Files:** Modify `Sources/GrafttyKit/Files/RemoteOpenStore.swift`, `Sources/Graftty/App/SocketRequestRouter.swift:747`. Test: `Tests/GrafttyKitTests/Files/RemoteOpenStoreTests.swift`.

**Produces:** `RemoteOpenStore.offer(...)` takes `listeners: WorktreeListeners` for a localhost link, and throws `Failure.outsideWorktree(UInt16)`.

- [ ] **Step 1: Failing test**
```swift
@Test("@spec PORTS-5.130: If graftty open would send another device a localhost link whose port no program in the agent's worktree listens on, then the host shall open nothing and the command shall fail and name the port.")
func openNeedsTheWorktreesServer() async   // no offer, no approval, message == "Port 5432 isn’t part of this worktree. Start the server in this worktree, then try again."
```
  Also: a port that the worktree owns is offered, and its approval for older devices carries the known server.
- [ ] **Step 2:** Run `--filter RemoteOpenStoreTests`. Expected: FAIL.
- [ ] **Step 3:** Check with `listeners.find` before the offer and its approval. Pass the found server to `approve(server:)`.
- [ ] **Step 4:** Run again. Expected: PASS. Commit.

### Task 2.2: `graftty open` on a runner

**Files:** Modify `Sources/GrafttyKit/Host/HeadlessHostControl.swift` (control message and `.openOnHost`), `Sources/GrafttyKit/Host/HeadlessHostPreview.swift`. Test: `Tests/GrafttyKitTests/Host/HeadlessOpenTests.swift`.

- [ ] **Step 1: Failing test:** `@spec PORTS-5.131: When an agent on a runner runs graftty open, the runner shall offer the link or file to the device that controls the pane, and if no device controls it, or the Mac that controls it can't open offers, the command shall fail and say which.` Message: "No device controls this pane. Open it in Graftty on your Mac, iPhone or iPad, then try again."
- [ ] **Step 2:** Run `--filter HeadlessOpenTests`. Expected: FAIL with "operation is unavailable on this host".
- [ ] **Step 3:** Route with `OpenResourceRouting.destination`, and use the same `RemoteOpenStore` that previews use. `.host` is the failure above, because a runner has no browser.
- [ ] **Step 4:** Run again, on Linux too with `graftty remote run --system linux` if it is offered. Expected: PASS. Commit.

### Task 2.3: Sign-ins that return to a runner

**Files:** Modify `Sources/GrafttyKit/Host/HeadlessHostControl.swift`, and move the Mac's `.authenticate` case into `Sources/GrafttyKit/Ports/SignInCallback.swift` so both hosts share it. Test: `Tests/GrafttyKitTests/Ports/SignInCallbackTests.swift`.

**Produces:** `SignInCallback.resolve(_ url: URL, bindings: [PortBinding]) -> WorktreeManagementResponse`

- [ ] **Step 1: Failing test:** `@spec PORTS-5.132: When a sign-in on a runner returns to localhost, the runner shall approve the return address only if a program in that worktree listens there.` Cases: the worktree's listener gives `.authentication`; another program's gives `authentication-unavailable`.
- [ ] **Step 2:** Run. Expected: FAIL.
- [ ] **Step 3:** Implement, and call it from both hosts.
- [ ] **Step 4:** Run again plus `SignInForwardsTests`. Expected: PASS. Commit.

## Pull request 3: the worktree window on a Mac

### Task 3.1: A proxy only for this Chrome, for all ports

**Files:** Move `ChromeNetworkProxy` from `Sources/GrafttyKit/Chrome/DedicatedChromeBackend.swift` to its own file. Create `Sources/GrafttyKit/Chrome/SocketPeerProcess.swift`. Test: `Tests/GrafttyKitTests/Apple/Chrome/WorktreeChromeProxyTests.swift`.

**Produces:**
```swift
typealias PageConnector = @Sendable (NWConnection, BrowserDestination) async throws -> Void
enum SocketPeerProcess { static func isOwned(localPort: UInt16, peerPort: UInt16, by root: pid_t) -> Bool }
```

- [ ] **Step 1: Failing tests**
  - `@spec PORTS-5.133: While a worktree window is open on a Mac, its proxy shall accept connections only from the browser that the application started for it.` A connection from the test process is closed before the handshake. One from a child of `root` succeeds.
  - `@spec PORTS-5.134: When a page in a worktree window uses any spelling of a loopback address, the application shall connect it to that worktree's port on the host and never to this Mac.` Cases: `localhost`, `localhost.`, `app.localhost`, `127.0.0.1`, `127.1`, `2130706433`, `::1`, `::ffff:7f00:1` reach the connector. `0.0.0.0`, `::`, and a name that resolves to 127.0.0.1 are refused. A decoy server on this Mac gets no connection in any case.
- [ ] **Step 2:** Run. Expected: FAIL.
- [ ] **Step 3:** Implement with libproc, as the port scanner does. Public addresses keep the current path.
- [ ] **Step 4:** Run with real Chrome, headless and with a throwaway profile, for the whole address list. Expected: PASS. Commit.

### Task 3.2: One window and one profile for each worktree

**Files:** Create `Sources/GrafttyKit/Chrome/WorktreePageBrowser.swift`, `Sources/GrafttyKit/Chrome/WorktreeBrowserProfiles.swift`, and tests for each beside Task 3.1's.

**Produces:**
```swift
public struct WorktreeBrowserID: Hashable, Codable, Sendable { public init(host: RemoteIdentityFingerprint, worktree: String) }
public actor WorktreePageBrowsers {
    public func open(_ url: URL, in id: WorktreeBrowserID, connect: @escaping PageConnector, onClose: @escaping @Sendable () async -> Void) async throws
}
public struct WorktreeBrowserProfiles { public func directory(for: WorktreeBrowserID) -> URL
    public func keepOnly(_ live: Set<WorktreeBrowserID>, on host: RemoteIdentityFingerprint) throws }
```

- [ ] **Step 1: Failing tests**
  - `@spec PORTS-5.135: When the user opens another port of a worktree whose window is open, the application shall open it as a tab in that window.`
  - `@spec PORTS-5.136: The application shall keep a worktree window's sign-ins between uses, separately for each worktree, and delete them when the worktree or its host is removed.` A cookie survives a second launch, isn't visible to another worktree, and is gone after `keepOnly([])`. An incomplete list from the host deletes nothing.
  - If a machine policy overrides the proxy, the window doesn't open: before the first page, Graftty loads a test address that only its proxy can answer.
- [ ] **Step 2:** Run. Expected: FAIL to compile.
- [ ] **Step 3:** Use Chrome's default context with the profile directory (mode 0700, in Application Support), because a separate context keeps nothing. Keep today's launch arguments.
- [ ] **Step 4:** Run. Expected: PASS. Commit.

### Task 3.3: Entry points and messages

**Files:** Create `Sources/GrafttyProtocol/WorktreePageMessage.swift`, `Sources/Graftty/Remote/MacToMac/RemoteWorktreePages.swift`. Modify `RemoteAgentLinks.swift`, `RemoteOpenArrivals.swift`, `RemoteMacsModel.swift`, `Sources/Graftty/Web/PairedDevicesSection.swift`, `Sources/Graftty/Views/HeaderPortChips.swift`, `Sources/Graftty/Views/PortChip.swift`, `Sources/Graftty/Views/RemoteWorkspaceContentView.swift`.

**Produces:** `WorktreePageMessage(refusal: PageRefusal, port: UInt16, host: String)` with `text`, `actions` and `reloadsWhenReady`.

- [ ] **Step 1: Failing tests** for the exact text of each message in the design's table, and:
  - `@spec PORTS-5.137: When the user opens a worktree's localhost page from a link, a port chip, the port list or graftty open, the application shall use that worktree's one window.`
  - `@spec PORTS-5.138: While nothing listens on a page's port, the application shall say so and load the page when the server returns.` The proxy's page checks every 2 seconds and reloads once.
  - `@spec PORTS-5.139: If a page uses a port outside its worktree, then the application shall fail that call and name the port once.`
  - `@spec PORTS-5.150: The application shall describe a device's port permission by what happens when that device opens a page of a worktree.` The text in Settings → Devices for "Ask through host": "Pages on localhost open without asking, with every port of their worktree. Graftty asks here before a page can use a server that accepts connections from the network."
  - A relayed page shows the relay text from Global Constraints.
  - `@spec PORTS-5.151: While a host asks about a page's server, the application shall show that it waits for the host, and shall load the page without another action when the host allows it.` Both windows, here and in Task 4.3. After Don't Allow: no further request until Try Again.
  - With an older host, the chip opens as today, and its menu says "Update Graftty on <host> to use its other ports."
- [ ] **Step 2:** Run each suite. Expected: FAIL.
- [ ] **Step 3:** Implement. One `RemoteWorktreePages` owns the access, the window and the messages. Chrome missing uses the existing `needsChrome` text and offers "Open in default browser".
- [ ] **Step 4:** Run. Expected: PASS. Try it with two Graftty test instances. Commit.

## Pull request 4: the worktree window on iPhone and iPad

### Task 4.1: Page view that sends everything to the host

**Files:** Modify `Sources/GrafttyMobileKit/UI/HostBrowserNetwork.swift`, `HostBrowserView.swift`. Create `Sources/GrafttyMobileKit/UI/WorktreePageNetwork.swift`, `WorktreeWebsiteData.swift`. Test: `Tests/GrafttyMobileKitTests/UI/WorktreePageTests.swift`.

**Produces:** `WorktreePageNetwork.start(url:access:data:connect:) async throws -> WKWebViewConfiguration`

- [ ] **Step 1: Failing tests** in the simulator, with the trial's two fake worktrees and decoys moved into a fixture:
  - `@spec PORTS-5.140: While a worktree page is open on iPhone or iPad, the application shall send its localhost traffic on any port through the host, and shall never let it reach the device's own servers.` Every row of the address table, for fetch and WebSocket. The decoys must get no connection.
  - `@spec PORTS-5.141: While pages of two worktrees that use one port number are open on iPhone or iPad, the application shall keep their servers and sign-ins apart.`
  - `@spec PORTS-5.142: When a worktree or its host is removed, the application shall delete that worktree's page data on iPhone and iPad.`
- [ ] **Step 2:** Run the suite with `xcodebuild test` on an iPhone and an iPad simulator, as the iOS job in `ci.yml` does. Expected: FAIL.
- [ ] **Step 3:** The proxy has no `matchDomains`. It handles names as "Public sites that a page uses" says. Test the lookup with a resolver that returns a public address first and 127.0.0.1 second: one lookup, and no connection to 127.0.0.1. Reuse `BrowserDestination` and the rules in `startRelayedPage` for the block list.
  Calls to a numeric address, in this order:
  1. *The page itself is at `127.0.0.1` or `[::1]`.* Open one listener, for that address and port, and let the rule pass only that one. If the number is in use here, say "Port 3000 is already used on this iPhone. Open localhost:3000 instead?"
  2. *A call to another numeric port, from any page.* Try one `redirect` rule from `127.0.0.1` to `localhost`. Use it only if fetch, WebSocket, worker, iframe and script tags all reach the worktree, and the server still sees the page's own origin. Otherwise keep the block. Graftty doesn't rewrite the page or its calls with a script.
  3. *Blocked calls.* If the page view can observe them without changing the page, show once: "This page called 127.0.0.1:3001, which doesn’t work on this iPhone. Use localhost:3001 in the page instead." Otherwise the ⋯ menu always has the line "Calls to 127.0.0.1 are blocked here. Use localhost in your page."

  Spec for the result: `@spec PORTS-5.148: If a page on iPhone or iPad calls a numeric loopback address that isn't its own, then the application shall not let the call reach the device's own servers, and shall tell the user to use localhost.` If the redirect rule passes, the text says that the call goes to the worktree instead.
- [ ] **Step 4:** Run. Expected: PASS. Commit.

### Task 4.2: Check the proxy before the first page

- [ ] **Step 1: Failing test:** `@spec PORTS-5.143: If a test address doesn't reach the host through the proxy before the first page loads, then the application shall open the page for its own port only, as before, and say that other ports don't work on this version of iOS.` Inject a check that fails.
- [ ] **Step 2:** Run. Expected: FAIL to compile.
- [ ] **Step 3:** Load `http://localhost:1/<random>` in a hidden page view with the same data store. Graftty's proxy answers it with the random value, without the host. Limit: 3 seconds. Keep a pass for the iOS build, and repeat the check after a failure. Text: "This version of iOS can open only this page’s own port. Pages that use a second port may not work."
- [ ] **Step 4:** Run. Expected: PASS. Commit.

### Task 4.3: Entry points, menu and messages

**Files:** Modify `HostBrowserView.swift`, `MobileAgentLink.swift`, `RemoteOpenButton.swift`, `MobileWorktreeReportTarget.swift`, `LocalBrowserController.swift`.

- [ ] **Step 1: Failing tests:** localhost links, the port list and offers all open `HostBrowserView`; a public sign-in link still opens in Safari; the ⋯ menu has "Open in Safari", "Copy address" and the ports; messages appear above the page, which stays; "Open it" after `.differentServer` calls `openPage(reusing:)`; after a disconnect the page stays and continues; after 60 seconds in the background, a fetch and a new WebSocket to a second port work, and the decoys get no connection.
  Certificates: `@spec PORTS-5.147: If a page's server uses a certificate that the device doesn't trust, then the application shall load nothing from it until the user accepts that certificate for that worktree, and shall ask again if the certificate changes.` Text: "localhost:3443 uses a certificate that this iPhone doesn’t trust. Continue only if you started this server." with Continue and Cancel. Cases: no answer loads nothing; the same certificate in another worktree asks again; a changed one asks again.
  Spec: `@spec PORTS-5.144: While a worktree page is open on iPhone or iPad, the application shall keep it in place when its server stops or its host disconnects, say why, and continue when they return.`
- [ ] **Step 2:** Run. Expected: FAIL.
- [ ] **Step 3:** Implement with `WorktreePageMessage` from Task 3.3. Update the specs that describe Safari for localhost links (CHROME-4.x, PORTS-5.66 to 5.69, 5.112, 5.122) in the tests that carry them.
- [ ] **Step 4:** Run on an iPhone and an iPad simulator. Expected: PASS. Commit.

## Pull request 5: default browser

### Task 5.1: Same port numbers, by choice

**Files:** Modify `Sources/GrafttyRemoteClient/Remote/LoopbackForwards.swift`, `RemoteWorktreePages.swift`, and the iPhone and iPad menu. Test: `Tests/GrafttyRemoteClientTests/Remote/WorktreeForwardsTests.swift`.

**Produces:** `LoopbackForwards.start(ports: Set<UInt16>, access: UUID, connect:)` and `update(ports:)`.

- [ ] **Step 1: Failing tests**
  - `@spec PORTS-5.145: When the user opens a worktree page in the default browser, the application shall listen on this device's loopback only, at the worktree's own port numbers, and shall add or remove ports as the worktree's servers start and stop.`
  - `@spec PORTS-5.146: If a port number is already used on this device, then the application shall not open the page in the default browser, and shall offer the worktree window.` Text: "Port 3000 is already used on this Mac. Open it in the worktree window instead?" For a second port that is in use, the page opens and the message names that port.
  - It stops when the user chooses Stop in the chip's menu, the host disconnects for good, or after 8 hours without a connection.
- [ ] **Step 2:** Run. Expected: FAIL to compile.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run. Expected: PASS. Commit.

### Task 5.2: Remove the random-port chip

- [ ] **Step 1:** Change the specs and tests that describe the random address (`grep -rn "forwardedPortURL\|forwardedURL" Sources Tests`) so that a chip for an older host opens the single-server window. Run them. Expected: FAIL.
- [ ] **Step 2:** Delete `RemoteMacsModel.forwardedPortURL`, `RemoteMacConnectionRegistry.forwardedURL`, `LocalPortForward` and `LocalForwardListener`.
- [ ] **Step 3:** Run the port, registry and SSH loopback suites, one at a time. Expected: PASS. Commit.
