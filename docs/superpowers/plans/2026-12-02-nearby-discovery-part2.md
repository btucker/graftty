# Nearby Discovery (Part 2) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A device on the same network finds a Mac whose Settings → Devices pane is open, asks to pair, and connects over Tailcat after a person accepts the request on that Mac.

**Architecture:** The Mac advertises a Bonjour service and runs a small TCP listener only while `PairingVisibility` is visible. A transport-free session type in `GrafttyProtocol` runs the commit/reveal exchange and derives the code, so the parser a stranger can reach is tested on Linux without sockets. Accept goes through the Part 1 `PairingRequestQueue`; the host then seals a short-lived invite, approved for that device's key and ID, and the device redeems it through the existing invite path.

**Tech Stack:** Swift 6, Swift Testing, CryptoKit / swift-crypto (SHA-256, HKDF, X25519, ChaChaPoly), Network.framework (`NWListener`, `NWBrowser`, `NWConnection`), SwiftUI.

**Spec:** `docs/superpowers/specs/2026-12-02-nearby-pairing-design.md`, section "Part 2: nearby discovery", read together with "Part 1 as built".

## Global Constraints

- Anti-goal that outranks convenience: no path lets a device become trusted without a person clicking Accept on that Mac. Nothing a stranger can reach before Accept touches terminals, files, trust stores or the Tailcat listener.
- The Tailcat address (it contains a shared secret) never appears in the Bonjour record or in any message before Accept. It crosses the LAN once, sealed to the device's key-agreement key.
- Bonjour service `_graftty-pair._tcp`. TXT keys: `v` (protocol version, `1`), `id` (device ID), `name`, `kind`, `fp` (identity-key fingerprint). Nothing else.
- Messages are length-prefixed JSON: 4-byte big-endian length, body at most 4096 bytes. Connection capped at 5 minutes. 10 seconds to deliver message 3. At most 8 open connections. One nearby request shown at a time.
- Nonces are 16 random bytes; commitments are SHA-256 of the nonce. Code is six digits, HKDF-SHA256, salt `graftty-pair-nearby-1`, over every field of messages 1–4, using `PairingVerificationCode.digits(salt:fields:)`.
- Three nearby requests that reach message 3 and do not end in Accept turn nearby pairing off until the person clicks Make Visible.
- The approved invite is valid for 120 seconds, bound to one identity key and one device ID, and redeems whether or not the pane is still visible.
- Visibility is `PairingVisibility` as built in Part 1; it fails closed. A host whose Tailcat listener is not up does not advertise.
- `@spec` EARS titles under `REMOTE-35.x`, no literal double quotes in titles; regenerate `SPECS.md`. `scripts/swiftpm` only. Protocol code and its tests compile on Linux; Network.framework and UI code are Apple-only (`#if canImport(Network)`), with tests under `Apple/` or a whole-file guard.
- New mobile test files must be added to the Xcode project, and the phone library must compile for the simulator before each push.
- Public repo: no private keys, addresses or personal data in code, tests or docs.

## Review Focus

- A relay between device and host that forwards messages unchanged except for its own keys: both screens must show different codes, and the attempt must count as a strike on the host.
- Oversized, truncated, out-of-order or repeated messages, and a length prefix larger than 4096: the connection closes and nothing is queued.
- An approved invite presented by another key, another device ID, after 120 seconds, or twice: refused, and nobody is enrolled.
- Visibility going false at each step (before message 1, between 3 and Accept, after Accept but before redemption): advertising and listening stop, pending requests fail, and only an already-accepted device can still finish.
- Local Network permission denied on either side: a clear message, no spinner that never ends.

---

### Task 1: Exchange messages, code and sealing (`GrafttyProtocol`)

**Files:**
- Create: `Sources/GrafttyProtocol/NearbyPairing.swift`
- Modify: `Sources/GrafttyProtocol/PairingVerificationCode.swift`
- Test: `Tests/GrafttyProtocolTests/NearbyPairingTests.swift`

**Interfaces — Produces:**

```swift
public enum NearbyPairing {
    public static let serviceType = "_graftty-pair._tcp"
    public static let protocolVersion = 1
    public static let maxMessageBytes = 4096
    public struct Hello: Codable, Equatable, Sendable {      // message 1
        public var version: Int, deviceID: String, displayName: String, deviceKind: RemoteDeviceKind
        public var identityKey: Data, agreementKey: Data, nonceCommitment: Data
    }
    public struct HostHello: Codable, Equatable, Sendable { public var identityKey: Data, nonceCommitment: Data }  // 2
    public struct Reveal: Codable, Equatable, Sendable { public var nonce: Data }                                   // 3 and 4
    public enum Outcome: Codable, Equatable, Sendable { case declined, accepted(sealedInvite: Data) }               // 6
    public enum Failure: Error, Equatable { case malformed, tooLarge, unexpected, badCommitment, unsupportedVersion, badKey }
    /// Splits a byte stream into message bodies; throws `.tooLarge` on a prefix over the cap.
    public struct Framer { public init(); public mutating func append(_ bytes: Data) throws -> [Data]; public static func frame(_ body: Data) -> Data }
    public static func commitment(to nonce: Data) -> Data
    public static func seal(_ invite: String, to agreementKey: Data, transcript: Data) throws -> Data
    public static func open(_ sealed: Data, with privateKey: Curve25519.KeyAgreement.PrivateKey, transcript: Data) throws -> String
}
/// Host side: feed bodies in order; never touches a socket or a store.
public struct NearbyPairingHostSession {
    public init(hostIdentityKey: RemoteIdentityPublicKey, nonce: Data = RunnerEnrollmentToken.makeNonce())
    public mutating func receiveHello(_ body: Data) throws -> Data            // returns message 2
    public mutating func receiveReveal(_ body: Data) throws -> (reply: Data, request: Hello, code: String)  // returns message 4
    public var transcript: Data { get }
}
/// Device side.
public struct NearbyPairingDeviceSession {
    public init(deviceID: String, displayName: String, kind: RemoteDeviceKind, identityKey: RemoteIdentityPublicKey,
                agreementKey: Curve25519.KeyAgreement.PrivateKey = .init(), nonce: Data = RunnerEnrollmentToken.makeNonce())
    public func hello() -> Data
    public mutating func receiveHostHello(_ body: Data) throws -> Data        // returns message 3
    public mutating func receiveHostReveal(_ body: Data) throws -> (hostKey: RemoteIdentityPublicKey, code: String)
    public func openOutcome(_ body: Data) throws -> String?                   // nil when declined
}
extension PairingVerificationCode { public static func nearby(transcript: Data) -> String }
```

`transcript` is the length-prefixed concatenation of the four message bodies exactly as sent. The seal uses X25519 with an ephemeral host key, HKDF-SHA256 with the transcript as info, and ChaChaPoly; the sealed blob is ephemeral public key ‖ combined box.

- [ ] **Step 1: Write failing tests** in `NearbyPairingTests.swift`:
  - `@spec REMOTE-35.1`: both sessions run to completion and derive the same six-digit code; changing any one field of any message (name, either key, either nonce) changes it.
  - `@spec REMOTE-35.2`: a reveal that does not match its commitment throws `.badCommitment` on either side, and the host session yields no request.
  - `@spec REMOTE-35.3`: `Framer` returns bodies split across arbitrary chunk boundaries; a prefix of 4097 throws `.tooLarge`; messages out of order, repeated, with a wrong version, a key that is not 32 bytes or a nonce that is not 16 bytes throw.
  - `@spec REMOTE-35.4`: an invite sealed to the device's agreement key opens only with that key and that transcript; a relay that substitutes its own keys in both directions gets two different codes and cannot open the payload.
- [ ] **Step 2:** Run `scripts/swiftpm test --filter NearbyPairingTests`; expect compile failure.
- [ ] **Step 3:** Implement the types above.
- [ ] **Step 4:** Run the filter again; confirm each test's own pass line.
- [ ] **Step 5:** Commit.

### Task 2: Invites approved for one device

**Files:**
- Modify: `Sources/GrafttyProtocol/RunnerInvite.swift` (`RunnerInviteBook`)
- Modify: `Sources/Graftty/App/TailcatMacHost.swift` (`inviteEnrollment`, new `makeApprovedInvite`)
- Test: `Tests/GrafttyKitTests/HostSetup/RunnerInviteTests.swift`, `Tests/GrafttyTests/Remote/TailcatMacHostTests.swift`

**Interfaces — Produces:**

```swift
extension RunnerInviteBook {
    /// A secret that enrolls exactly this key and device ID without a prompt.
    public func issueApproved(for key: RemoteIdentityPublicKey, deviceID: String, lifetime: TimeInterval = 120) -> (secret: Data, expiresAt: Date)
    public enum Approval: Equatable { case none, approved, approvedForAnother }
    /// Whether an outstanding secret is approved for this key and ID. Does not consume.
    public func approval(of secret: Data, key: RemoteIdentityPublicKey, deviceID: String) -> Approval
}
extension TailcatMacHost {
    func makeApprovedInvite(for key: RemoteIdentityPublicKey, deviceID: String) -> HostInvite?
}
```

In `inviteEnrollment`, before the `isAccepting` check: `.approved` redeems the secret and returns `.enrolled` (still refusing a device ID already trusted with another key, and still requiring a valid request); `.approvedForAnother` returns `.refused` without spending; `.none` continues to the Part 1 path unchanged.

- [ ] **Step 1: Write failing tests:**
  - `@spec REMOTE-35.5`: an approved invite presented by its key and device ID enrolls at once with `isAccepting` false and raises no request; a second presentation is refused.
  - `@spec REMOTE-35.6`: the same invite presented by another key or another device ID, or after 120 seconds (inject the book's clock), is refused, enrolls nobody and raises no request.
  - An ordinary invite still waits for approval (guard against the approved path leaking).
- [ ] **Step 2–5:** Run red, implement, run green (`RunnerInviteTests|TailcatMacHostTests`), commit.

### Task 3: Who may ask, and how often

**Files:**
- Create: `Sources/Graftty/Remote/Pairing/NearbyPairingGate.swift`
- Modify: `Sources/Graftty/Remote/Pairing/PairingVisibility.swift` (several observers instead of one closure)
- Test: `Tests/GrafttyTests/Remote/NearbyPairingGateTests.swift`, `Tests/GrafttyTests/Remote/PairingVisibilityTests.swift`

**Interfaces — Produces:**

```swift
extension PairingVisibility {
    /// Replaces `onVisibilityChanged`; every observer is called after each change.
    func observe(_ observer: @escaping (Bool) -> Void)
}
/// The limits on strangers, with no sockets in it.
@MainActor final class NearbyPairingGate: ObservableObject {
    static let maxConnections = 8, strikeLimit = 3
    enum State: Equatable { case off, starting, visible, turnedOff }   // turnedOff: three failed requests
    @Published private(set) var state: State
    init(visibility: PairingVisibility, hostReady: @escaping () -> Bool)
    func admitConnection(from address: String) -> Bool        // false past 8 or for a declined address
    func connectionClosed(from address: String)
    func admitRequest(key: RemoteIdentityPublicKey, address: String) -> Bool   // false for a declined key
    func requestEnded(_ decision: PairingDecision, key: RemoteIdentityPublicKey, address: String)
    func makeVisible()                                         // the button; clears strikes and calls visibility.resume()
    func hostReadinessChanged()
}
```

Declined keys and addresses, and the strike count, are cleared each time visibility goes from false to true. `requestEnded` counts a strike for every decision except `.accepted`. `state` is `.visible` only when visibility is true, the host is ready and strikes are under the limit.

- [ ] **Step 1: Write failing tests:**
  - `@spec REMOTE-35.7`: three requests that end without Accept turn the state to `.turnedOff`, further connections are refused, and `makeVisible()` restores `.visible`.
  - `@spec REMOTE-35.8`: a ninth connection is refused; a declined key and its address are refused until the pane is next shown.
  - `@spec REMOTE-35.9`: the state is `.starting` while the host is not ready and `.off` whenever visibility is false.
  - Visibility notifies two observers (the queue still clears its requests).
- [ ] **Step 2–5:** Red, implement (update `PairingRequestQueue` to use `observe`), green, commit.

### Task 4: Advertise and listen (Mac host, Apple-only)

**Files:**
- Create: `Sources/Graftty/Remote/Pairing/NearbyPairingListener.swift`
- Modify: `Sources/Graftty/App/AppServices.swift`, `Sources/Graftty/App/GrafttyApp+WebRTCHostChannels.swift` (construct and start with the host identity), `scripts/bundle.sh` (`NSBonjourServices` with `_graftty-pair._tcp`)
- Test: `Tests/GrafttyTests/Remote/NearbyPairingListenerTests.swift`

**Interfaces — Consumes:** Tasks 1–3, `PairingRequestQueue.submit`. **Produces:**

```swift
@MainActor final class NearbyPairingListener {
    struct Identity { let deviceID: RemoteDeviceID, displayName: String, kind: RemoteDeviceKind, key: RemoteIdentityPublicKey }
    init(gate: NearbyPairingGate, queue: PairingRequestQueue, identity: @escaping () -> Identity?,
         makeApprovedInvite: @escaping (RemoteIdentityPublicKey, String) -> HostInvite?,
         messageDeadline: Duration = .seconds(10), connectionLimit: Duration = .seconds(300),
         port: NWEndpoint.Port = .any, advertise: Bool = true)
    /// The port being listened on, or nil while not visible. Tests connect to it on loopback.
    private(set) var port: UInt16?
    static func txtRecord(for identity: Identity) -> [String: String]
}
```

It starts an `NWListener` with the Bonjour service when `gate.state` becomes `.visible` and cancels the listener and every connection when it leaves that state. Each connection: `gate.admitConnection`, run `NearbyPairingHostSession`, after message 3 `gate.admitRequest` then `queue.submit(PairingRequest(origin: .nearby, code:))`, send message 4, await the decision, send `Outcome`, `gate.requestEnded`, close. A connection closing withdraws its request (`queue.withdraw`).

- [ ] **Step 1: Write failing tests** (loopback `NWConnection` against `advertise: false`, device side driven by `NearbyPairingDeviceSession`):
  - `@spec REMOTE-35.10`: with the pane visible, a device that completes the exchange is shown in the queue with the code it derived; Accept delivers a sealed invite it can open, bound to its key and ID.
  - `@spec REMOTE-35.11`: when visibility goes false the listener's port becomes nil, open connections close and the shown request ends as unavailable.
  - `@spec REMOTE-35.12`: a connection that has not sent message 3 within the deadline (use 200 ms) is closed and nothing is queued; malformed or oversized input closes it.
  - `@spec REMOTE-35.13`: the TXT record holds exactly `v`, `id`, `name`, `kind`, `fp`.
  - Decline sends `declined` and the device's next connection is refused.
- [ ] **Step 2–5:** Red, implement, green, commit.

### Task 5: Find and ask (device side, Apple-only)

**Files:**
- Create: `Sources/GrafttyRemoteClient/Remote/NearbyHostBrowser.swift`, `Sources/GrafttyRemoteClient/Remote/NearbyPairingClient.swift`
- Test: `Tests/GrafttyRemoteClientTests/NearbyPairingClientTests.swift`

**Interfaces — Produces:**

```swift
public struct NearbyHost: Identifiable, Equatable, Sendable {
    public let id: String            // device ID from TXT
    public let displayName: String, kind: RemoteDeviceKind, fingerprint: String
    public let endpoint: NWEndpoint
    public init?(txt: [String: String], endpoint: NWEndpoint)   // nil for another version or missing keys
}
@MainActor public final class NearbyHostBrowser: ObservableObject {
    public enum State: Equatable { case looking, denied, failed(String) }
    @Published public private(set) var hosts: [NearbyHost]
    @Published public private(set) var state: State
    public func start(); public func stop()
}
public enum NearbyPairingError: Error, Equatable, LocalizedError { case declined, hostMismatch, unreachable, turnedOff }
public struct NearbyPairingClient: Sendable {
    public typealias Transport = @Sendable (NWEndpoint) async throws -> (send: @Sendable (Data) async throws -> Void, receive: @Sendable () async throws -> Data, close: @Sendable () -> Void)
    public init(transport: @escaping Transport = NearbyPairingClient.network)
    /// Runs the exchange, reports the code, and returns the invite once the host accepts.
    public func requestInvite(from host: NearbyHost, deviceID: RemoteDeviceID, displayName: String, kind: RemoteDeviceKind,
                              identityKey: RemoteIdentityPublicKey, onCode: @Sendable (String) -> Void) async throws -> HostInvite
}
```

`requestInvite` throws `.hostMismatch` when the key from message 2 does not match the advertised fingerprint or the returned invite's identity key. Cancelling the task closes the connection. The caller then redeems the invite with `TailcatInviteClient.redeem` (no second wait: the host enrolls an approved invite at once).

- [ ] **Step 1: Write failing tests** with an in-memory transport wired to `NearbyPairingHostSession`:
  - `@spec REMOTE-35.14`: on Accept the client returns an invite whose identity key is the host key it saw, after reporting the same code the host derived.
  - `@spec REMOTE-35.15`: a declined request throws `.declined`; a host key that differs from the advertised fingerprint throws `.hostMismatch` before any code is reported; cancelling closes the transport.
  - `NearbyHost(txt:)` rejects another protocol version and missing keys.
- [ ] **Step 2–5:** Red, implement, green, commit.

### Task 6: The Mac's Devices pane

**Files:**
- Modify: `Sources/Graftty/Views/Settings/DevicesSettingsPane.swift`, `Sources/Graftty/GrafttyApp.swift`
- Create: `Sources/Graftty/Views/Settings/NearbyHostsSection.swift`
- Test: `Tests/GrafttyTests/Settings/DevicesSettingsPaneTests.swift`

Status row from `NearbyPairingGate.State` and `PairingVisibility`: `visible` → "Visible to nearby devices while this pane is open"; idle pause → "Not visible to nearby devices" with **Make Visible**; `turnedOff` → "Nearby pairing turned off after three requests that were not accepted" with **Make Visible**; `starting` → "Starting…"; Local Network denied → "Nearby pairing needs Local Network access" with a button that opens System Settings. The Nearby section lists `NearbyHostBrowser.hosts` with **Connect**, shows saved hosts as "Already added" with no button, and when empty shows "Looking for hosts on this network…" and "To find a Mac, open Settings → Devices on it and keep it open." Connect runs `requestInvite`, shows `InviteApprovalWaiting`, then redeems through `RunnerInviteRedemption` and saves the host. The browser runs only while the pane is shown, and never lists this Mac.

- [ ] **Step 1: Write failing tests** for the pure parts: `@spec REMOTE-35.16` status row text and button for each state; `@spec REMOTE-35.17` row model (Connect, Already added, this Mac omitted, empty-state copy).
- [ ] **Step 2–5:** Red, implement, green, commit.

### Task 7: The phone's Add Host screen

**Files:**
- Modify: `Sources/GrafttyMobileKit/Hosts/AddHostView.swift`, `Apps/GrafttyMobile/GrafttyMobile/Info.plist` (`NSBonjourServices`), the Xcode project (new test file membership)
- Test: `Tests/GrafttyMobileKitTests/Hosts/NearbyHostRowsTests.swift`

A **Nearby** section above the invite field with the same row model, empty state and waiting display as the Mac. Denied Local Network access shows "Graftty needs Local Network access to find hosts nearby" with a link to Settings. Cancel, leaving the screen or backgrounding ends the attempt, as in Part 1.

- [ ] **Step 1: Write the failing row-model test** (`@spec REMOTE-35.18`), sharing the row model from Task 6 if it can live in `GrafttyRemoteClient`.
- [ ] **Step 2:** Implement; compile with `scripts/swiftpm build --target GrafttyMobileKitTests --triple arm64-apple-ios17.0-simulator --sdk $(xcrun --sdk iphonesimulator --show-sdk-path)`.
- [ ] **Step 3:** Confirm the new test's own pass line in iOS CI, not just a green run.
- [ ] **Step 4:** Commit.

### Task 8: Docs, gates and review

- [ ] Update `docs/remote-macs.md`: a "Pair with a Mac nearby" section, what the Mac advertises, when it is visible, the three-strikes rule, and that the invite path still works from any network.
- [ ] `scripts/generate-specs.py` and `--check`; `scripts/check-linux-test-allowlist.py`.
- [ ] Run the filtered suites for every task and the Linux-compiled protocol tests; confirm each REMOTE-35.x pass line.
- [ ] One fresh whole-branch review on the most capable model, briefed on the anti-goal; then `/code-review xhigh --fix`.
- [ ] Manual pass in a running build with the screen unlocked: two Macs, and a phone, on one network — find, compare codes, Accept, connect; then Decline; then close the pane mid-request; then deny Local Network access.
- [ ] Open a PR stacked on #934 listing what was and was not verified.
