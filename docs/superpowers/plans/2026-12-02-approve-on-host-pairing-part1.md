# Approve-on-host pairing, Part 1 (invites) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Redeeming an invite on a Mac host raises an Accept prompt on that host's Devices pane, and enrolls only on Accept.

**Architecture:** The SSH sign-in delegate's invite hook becomes a three-way start (refused, enrolled, pending). The Mac host answers `pending` for a valid invite and resolves it from a main-actor request queue that the Devices pane presents as a sheet. Clients put a nonce in the enrollment token, show the derived code, and wait up to the approval window. Runners keep answering synchronously.

**Tech Stack:** Swift 6, SwiftUI, SwiftNIO SSH, CryptoKit / swift-crypto, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-02-nearby-pairing-design.md` (Part 1 only; Part 2 gets its own plan after this lands).

## Global Constraints

- "First time" = device ID and key not in `TrustedPeerStore`. A trusted key never prompts. A known device ID with a different key is refused before anything is queued or consumed.
- Accept consumes the secret and enrolls with `.defaultsAfterPairing`. Decline consumes the secret. Timeout (120 s) or the pane going hidden fails without consuming.
- Pane not visible when the invite arrives: fail at once, secret not consumed.
- One pending request per invite secret; a second is refused without consuming.
- Queue: one shown, at most four waiting, further refused.
- The 30 s unauthenticated deadline in `DirectSSHHostServer` is extended to 150 s only for a connection whose valid, unexpired secret is pending.
- Code: six digits, HKDF-SHA256 over host key, device key, invite secret, token nonce (16 random bytes).
- Invite format unchanged; token gains optional `nonce`.
- Visible = Settings window on screen, Devices tab selected, screen unlocked, under 10 minutes since last interaction; a shown request counts as interaction; fails closed.
- Runners (`GrafttyRunner`) enroll on the secret alone, unchanged. Clients show no code and do not wait for a `.linux` invite.
- Client message when not accepted: the host did not accept; open Settings → Devices on it and try again; if it was declined or the invite was already used, copy a new one.
- Only the client's 10 s sign-in wait is lengthened (to 150 s, Mac invites only).
- `@spec` EARS titles, no literal double quotes, `scripts/generate-specs.py`; `scripts/swiftpm` only; filtered suites locally (the unfiltered suite hangs on this Mac), CI is the full gate.
- Part 1 status row copy (designer call): `Devices can be accepted while this pane is open` / after idle: `Paused after 10 minutes` with a **Resume** button.

## Review Focus

- A holder of a stolen invite sends many sign-ins: only one pending per secret, queue never exceeds five, each held connection ends by 150 s.
- The pane closes or idles while a request is shown or queued: every waiter resolves to refusal, no secret consumed, no sheet left behind.
- The requesting connection drops while pending: its request leaves the queue and its per-secret slot is freed.
- Accept races with invite expiry or with another Accept that already used the secret: no enrollment, sign-in fails.
- A new client against an old Mac host succeeds immediately and never leaves the waiting text on screen.

---

### Task 1: Token nonce, verification code, peekable invite book

**Files:**
- Modify: `Sources/GrafttyProtocol/RunnerInvite.swift`
- Create: `Sources/GrafttyProtocol/PairingVerificationCode.swift`
- Test: `Tests/GrafttyKitTests/HostSetup/RunnerInviteTests.swift`

**Interfaces — Produces:**
- `RunnerEnrollmentToken.nonce: Data?` (init param `nonce: Data? = nil`; a token decodes without it; when present it must be 16 bytes or the token is rejected).
- `RunnerEnrollmentToken.makeNonce() -> Data` (16 random bytes).
- `RunnerInviteBook.isOutstanding(_ secret: Data) -> Bool` (prunes, does not consume).
- `enum PairingVerificationCode { static func invite(hostKey: RemoteIdentityPublicKey, deviceKey: RemoteIdentityPublicKey, secret: Data, nonce: Data) -> String }` — six decimal digits, zero padded; HKDF-SHA256, salt `graftty-pair-invite-1`, input = length-prefixed concatenation of the four fields, first 4 bytes big-endian mod 1 000 000.

- [ ] Tests (RED): token round-trips with and without nonce; a 15-byte nonce is rejected; `isOutstanding` is true for an issued secret, stays true when asked twice, false after `redeem` and after expiry; the code is six digits, deterministic, and changes when any one input changes. `@spec REMOTE-34.1`: The pairing verification code shall be six digits derived from the host key, the device key, the invite secret and the device nonce.
- [ ] Implement; run `scripts/swiftpm test --filter RunnerInviteTests`; confirm pass lines.
- [ ] Commit.

### Task 2: Pending enrollment in the SSH sign-in

**Files:**
- Modify: `Sources/GrafttyHostAgent/SSH/SSHUserAuthDelegate.swift`, `SSHHostSessionConfiguration.swift`, `SSHServerSetup` (wherever `enroll:` is threaded), `Sources/GrafttyHostAgent/DirectSSHHostServer.swift`, `Sources/GrafttyRunner/HostService.swift`, `Sources/Graftty/App/TailcatMacHost.swift` (adapt only, behavior change is Task 3)
- Test: `Tests/GrafttyTests/Remote/SSH/SSHInviteEnrollmentTests.swift`, `Tests/GrafttyRunnerTests/InviteEnrollmentTests.swift`

**Interfaces — Produces:**
```swift
public enum InviteEnrollmentStart: Sendable {
    case refused
    case enrolled(TrustedPeer)
    /// `decision` resolves once; `cancel` is called if the connection ends first.
    case pending(decision: @Sendable () async -> TrustedPeer?, cancel: @Sendable () -> Void)
}
public typealias InviteEnrollment = @Sendable (RunnerEnrollmentToken, RemoteIdentityPublicKey) -> InviteEnrollmentStart
```
- `SSHUserAuthDelegate.init(..., onEnrollmentPending: (@Sendable (_ cancel: @escaping @Sendable () -> Void) -> Void)? = nil)`.
- `DirectSSHHostServer.pendingEnrollmentDeadline: TimeAmount = .seconds(150)` (settable for tests).

Behavior: for an unknown key with a parsable token, `.refused` fails, `.enrolled` continues exactly as today, `.pending` calls `onEnrollmentPending(cancel)` then awaits `decision` in a Task and completes the promise on the channel's event loop with the same success path (permission check, registry, callbacks). `DirectSSHHostServer` wires `onEnrollmentPending` to replace the 30 s deadline task with one at `pendingEnrollmentDeadline` and to call `cancel` when the channel closes. The runner's hook returns `.enrolled` / `.refused` with unchanged logic.

- [ ] Tests (RED): pending then accepted signs in; pending then nil fails; a pending connection is not closed at the 30 s mark but is at the pending deadline (use short injected values: 0.2 s and 1 s); a connection with no valid token still closes at the short deadline; closing the client while pending calls `cancel`; runner tests unchanged and green. `@spec REMOTE-34.2`: While an invite sign-in waits for approval, the host shall keep that connection open for the approval window and shall keep the ordinary sign-in deadline for every other connection.
- [ ] Implement; run `scripts/swiftpm test --filter "SSHInviteEnrollmentTests|InviteEnrollmentTests|SSHAuthLoopbackTests|TailcatMacHostTests"`.
- [ ] Commit.

### Task 3: Request queue, visibility state and the Mac host hook

**Files:**
- Create: `Sources/Graftty/Remote/Pairing/PairingRequestQueue.swift`, `Sources/Graftty/Remote/Pairing/PairingVisibility.swift`
- Modify: `Sources/Graftty/App/TailcatMacHost.swift`, `Sources/Graftty/App/GrafttyApp+WebRTCHostChannels.swift`, `AppServices` (own one queue and one visibility object)
- Test: `Tests/GrafttyTests/Remote/PairingRequestQueueTests.swift`, `PairingVisibilityTests.swift`, `TailcatMacHostTests.swift`

**Interfaces — Produces:**
```swift
struct PairingRequest: Identifiable, Equatable, Sendable {
    enum Origin: Sendable { case invite, nearby }
    let id: UUID; let deviceID: RemoteDeviceID; let displayName: String
    let kind: RemoteDeviceKind; let publicKey: RemoteIdentityPublicKey
    let origin: Origin; let code: String
}
enum PairingDecision: Sendable { case accepted, declined, expired, unavailable }

@MainActor final class PairingRequestQueue: ObservableObject {
    @Published private(set) var current: PairingRequest?
    init(visibility: PairingVisibility, approvalWindow: Duration = .seconds(120),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) })
    func submit(_ request: PairingRequest) async -> PairingDecision   // .unavailable when hidden or full
    func withdraw(_ id: UUID)                                          // requester went away
    func accept(_ id: UUID); func decline(_ id: UUID)
}

@MainActor final class PairingVisibility: ObservableObject {
    @Published private(set) var isVisible: Bool
    @Published private(set) var isPausedForIdle: Bool
    init(idleLimit: Duration = .seconds(600), now: @escaping () -> ContinuousClock.Instant = { .now })
    func update(paneShown: Bool? = nil, windowOnScreen: Bool? = nil, screenLocked: Bool? = nil)
    func noteInteraction(); func resume(); func tick()   // tick re-evaluates the idle limit
}
```
The queue observes visibility: going hidden resolves every waiter `.unavailable` and clears `current`. While `current != nil` the queue calls `visibility.noteInteraction()` on each tick so a shown request never idles out.

`TailcatMacHost.inviteEnrollment(book:trustedPeerStore:hostKey:queue:)` returns:
- `.refused` when the request is invalid, the device ID is trusted with another key, the secret is not outstanding, the token has no nonce, or that secret already has a pending request (tracked in a lock-protected set);
- otherwise `.pending`: `decision` submits a `PairingRequest` with the invite code; on `.accepted` it runs `book.redeem` then `enrollWithoutReplacingIdentity` and returns the peer (nil if either fails); on `.declined` it runs `book.redeem` and returns nil; otherwise nil. The per-secret slot is freed in every path; `cancel` withdraws the request.

- [ ] Tests (RED) covering each Global Constraint above and each Review Focus line, with injected sleep and clock. Specs: `REMOTE-34.3` first-time invite waits for Accept; `34.4` decline spends the invite, timeout and hidden do not; `34.5` one pending request per secret; `34.6` queue holds one shown and four waiting; `34.7` visibility rule; `34.8` changed identity refused before the invite is spent.
- [ ] Implement; run `scripts/swiftpm test --filter "PairingRequestQueueTests|PairingVisibilityTests|TailcatMacHostTests"`.
- [ ] Commit.

### Task 4: The Accept sheet and visibility wiring in Settings

**Files:**
- Create: `Sources/Graftty/Views/Settings/PairingRequestSheet.swift`, `Sources/Graftty/Views/Settings/PairingVisibilityObserver.swift`
- Modify: `Sources/Graftty/Views/Settings/DevicesSettingsPane.swift`, `Sources/Graftty/GrafttyApp.swift`
- Test: `Tests/GrafttyTests/Settings/DevicesSettingsPaneTests.swift`

- Sheet (`.sheet(item:)` on the pane, bound to `queue.current`): title `<name> wants to connect to this Mac`, `Check that it shows the same code:` with the code spaced in pairs of digits, device kind, Decline (cancel role) and Accept (default). Static `PairingRequestSheet.copy(for:) -> (title: String, codeDisplay: String)` holds the strings for tests.
- Observer: an `NSViewRepresentable` reporting the hosting window's `occlusionState`/`isMiniaturized`/close, plus `com.apple.screenIsLocked` / `screenIsUnlocked` distributed notifications, into `visibility.update`. `paneShown` follows the pane's `onAppear`/`onDisappear`. Local mouse and key events in that window call `noteInteraction()`. A 30 s timer calls `tick()`.
- Status row at the top of Pair, with the copy from Global Constraints; **Resume** calls `visibility.resume()`.
- After Accept the paired-devices list reloads.

- [ ] Tests (RED): sheet copy; code display `47 19 26`; status row text for visible and paused. `@spec REMOTE-34.9`: While a pairing request is waiting, the Devices pane shall show the requesting device's name and its verification code with Accept and Decline.
- [ ] Implement; build; run the Settings suites.
- [ ] Commit.

### Task 5: Clients show the code and wait

**Files:**
- Modify: `Sources/GrafttyRemoteClient/Remote/TailcatInviteClient.swift`, `RunnerInviteEnrollment.swift`, `DirectSSHHostConnection.swift`, `Sources/Graftty/HostSetup/RunnerInviteRedemption.swift`, `Sources/Graftty/Views/AddRemoteMacSheet.swift`, `Sources/GrafttyCLI/RemoteSetupLinux.swift`, `Sources/GrafttyMobileKit/Hosts/AddHostView.swift`
- Test: `Tests/GrafttyRemoteClientTests/TailcatInviteClientTests.swift`, `Tests/GrafttyTests/HostSetup/RunnerInviteRedemptionTests.swift`, mobile tests beside `AddHostView` if a pure seam exists

**Interfaces — Produces:**
- `DirectSSHHostConnection.init(..., authenticationTimeout: TimeAmount = .seconds(10))`.
- `TailcatInviteClient.Enroll` gains a trailing `authenticationTimeout: TimeAmount`.
- `TailcatInviteClient.redeem(..., onAwaitingApproval: (@Sendable (_ code: String) -> Void)? = nil)`: for `.mac` invites generates a nonce, puts it in the token, calls `onAwaitingApproval` with the code before enrolling, and enrolls with 150 s; for `.linux` invites no nonce callback and 10 s.
- `TailcatInviteClientError.notAccepted` with the combined message; for a Mac invite both `authenticationRejected` and the sign-in timeout map to it.

UI: Add Remote Mac sheet and mobile Add Host show `Waiting for <host> to accept…` and `Check that <host> shows this code: 47 19 26` while pending, and clear them on success or failure. Mobile sets `UIApplication.shared.isIdleTimerDisabled` while waiting. The CLI prints the code and the waiting line to stderr and applies the same timeout and message.

- [ ] Tests (RED): Mac invite token carries a 16-byte nonce and the callback code equals `PairingVerificationCode.invite` for it; Linux invite token has no nonce and no callback; timeout value per kind; error mapping. `@spec REMOTE-34.10`: When redeeming a Mac host's invite, the application shall show the verification code and wait for the host to accept. `@spec REMOTE-34.11`: If a Mac host does not accept an invite, then the application shall say the host did not accept and how to retry.
- [ ] Implement; run the client and redemption suites; compile the iOS target if the simulator build is available locally, otherwise note it for CI.
- [ ] Commit.

### Task 6: Docs, specs, gate

- [ ] `docs/remote-macs.md` pairing and trust sections: Accept on the host, the code, pane must be open, decline spends the invite, runners unchanged. `docs/remote-runner.md` only if it says a Mac invite enrolls immediately.
- [ ] `scripts/generate-specs.py`; `--check`.
- [ ] Run every suite named above plus `RemoteMacsModelTests`, `PairedDevicesSection`, `SettingsTabTests`; `scripts/check-linux-test-allowlist.py`.
- [ ] `/code-review xhigh --fix`, then PR stacked on #928 (or on main if #928 has merged), confirm CI.
