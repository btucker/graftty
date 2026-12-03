# Approve-on-host pairing and nearby discovery

Date: 2026-12-02. Scope: the macOS app as host and client, GrafttyMobile as client.
Linux runners are unchanged.

## Intent

Since #919 the only way to pair is to copy a one-time invite on the host and paste it on
the other device. The user wants hosts on the local network to be found without pasting
anything, with the Tailcat connection set up automatically afterwards.

The user is "super afraid of opening up a path for anyone to access". That fear outranks
convenience everywhere in this design.

## Decided by the user

- A device connecting to a host for the first time needs an **Accept click on the host**.
- That applies to a pasted invite too. Ideally "it's all the same logic": one approval path.
- A host is discoverable, and takes nearby requests, **only while its Settings → Devices
  pane is open**. The UI must make that requirement clear.

## Goals

- One request-and-approve path on a Mac host for every first connection.
- A nearby Mac or iPhone can find a host whose Devices pane is open, ask to connect, and
  after Accept is saved and connected over Tailcat with nothing pasted.
- When the Devices pane is not open, the host exposes exactly what it exposes today.

## Non-goals

- Connecting without an Accept click, for any device, ever.
- Always-on discovery, or discovery of Linux runners.
- QR codes, wake-on-LAN, or any LAN transport for the connection itself. The LAN carries
  only the pairing request; every connection still runs over Tailcat.
- Changing how already-paired devices connect. No prompt appears for them.

## Anti-goals

- A stranger on the network reaching any code beyond "read one small message and show a
  prompt", or reaching anything at all while the pane is closed.
- The host's Tailcat address appearing on the network unencrypted. It contains a shared
  secret (`TailcatEndpoint`: "Delivered only over a paired SSH channel or invite").
- A prompt that can be made to look like the user's own device by someone else.
- Prompts appearing over the user's work. Approval lives on the Devices pane only.

## Approaches considered

- **A. Advertise the Tailcat address over Bonjour.** Simplest, but everyone on the Wi-Fi
  learns the address and can reach the real listener at any time. Rejected.
- **B. Advertise name and identity only; take the request on a small local listener;
  hand over access after Accept.** Keeps the address secret. Brings back a LAN listener,
  far smaller than the one #919 removed and alive only while the pane is open. **Chosen**
  (designer's call; the user asked for the write-up after seeing it recommended).
- **C. Advertise a second, throwaway Tailcat address for requests.** No LAN listener, but
  it depends on Tailcat offering a cheap second address. Not verified, so not chosen.

## Design

Two parts, shippable in this order. Part 1 changes shipped invite behavior; Part 2 adds
discovery on top of it.

### Part 1: one approval path on a Mac host

**What "first time" means.** The device's ID and key are not in `TrustedPeerStore`. A
trusted device never raises a prompt. A known device ID presenting a different key is
refused before anything is queued or consumed, never offered for approval. (Today that
case is refused only after the invite secret has been spent; the new flow checks first.)

**Requests.** The host keeps a queue of pending pairing requests owned by one main-actor
object. A request carries the device's name, kind, device ID, public key, how it arrived
(invite or nearby) and a verification code. Invite and nearby requests share one queue:
one request is shown at a time, at most four wait behind it, and further ones are
refused. That queue is also the cap on sign-ins held open.

**The sheet.** A sheet on the Devices pane:

```
"Ben's iPhone" wants to connect to this Mac
Check that it shows the same code:   4 7 1 9 2 6
                                 [ Decline ]   [ Accept ]
```

Accept enrolls the device with today's `.defaultsAfterPairing` capabilities, so it
appears in "Can connect to this Mac". The requesting device shows the same code with
"Waiting for <host> to accept…". Requests are only shown while the Devices pane is
visible, by the full rule under Visibility in Part 2; the visibility object is built in
Part 1 and gains advertising in Part 2. Nothing is presented from anywhere else in the
app. A request being shown counts as interaction, so the idle limit never dismisses a
sheet the user is reading.

**Invites.** Redeeming an invite on a Mac host no longer enrolls immediately.

- Today `SSHUserAuthDelegate` calls the synchronous `InviteEnrollment` hook, which
  consumes the secret and trusts the key. The delegate already answers through an
  `EventLoopPromise`, so enrollment becomes asynchronous: the host checks the secret is
  valid and unexpired *without consuming it*, queues a request, and resolves the promise
  when the user decides.
- **Accept** consumes the secret, enrolls, and succeeds the sign-in. **Decline** consumes
  the secret (a declined invite is treated as leaked) and fails. **Timeout** after two
  minutes, or the pane closing, fails without consuming the secret, so the same invite
  can be tried again until it expires.
- If the Devices pane is not visible when an invite arrives, the sign-in fails at once
  without consuming the secret.
- Only one request per invite secret may be pending. A second sign-in with the same
  secret is refused without consuming it. If a stranger's request is declined the secret
  is gone, and the user copies a new invite; that is the intended result for a leaked
  invite.
- `DirectSSHHostServer` closes any connection that has not signed in within 30 seconds.
  That deadline is extended to the approval wait only for a connection whose valid,
  unexpired invite secret has been queued. Every other connection keeps 30 seconds.
- The enrollment token (the SSH username, which travels encrypted to the pinned host)
  gains a random 16-byte nonce chosen by the device. The verification code is six digits
  derived (HKDF-SHA256) from the host key, the device key, the invite secret and that
  nonce. Without the nonce, someone holding a stolen invite who also knew the device's
  public key could generate keys until their prompt showed the same code.
- The invite format does not change; the token format does.

**Client side** (`TailcatInviteClient`, used by Mac and iOS). While the sign-in is
pending the client shows the code and the waiting text. Sign-in failure cannot say why,
so one message covers it: the host did not accept; open Settings → Devices on it and try
again; if it was declined or the invite was already used, copy a new one. The client
waits up to the host's two minutes plus margin instead of today's short connect timeout.
`graftty remote add-runner` redeems in the CLI process, so it waits there and prints the
code; the socket request that saves the result afterwards keeps its short limit. Of the
client's two timeouts only the 10-second sign-in wait is lengthened; Tailcat's dial
timeout stays. On the phone the screen is kept awake while waiting; if the app is
backgrounded the request is lost and the user starts again.

**Runners.** `GrafttyRunner`'s `inviteEnrollment` is untouched: a runner has no screen,
so its invite secret alone still enrolls. Clients redeeming a runner invite
(`hostKind == .linux`) show no code and do not wait for approval.

**Version skew.**
- New client, old Mac host: enrolls immediately as today. The client must treat a prompt
  success as success and drop the waiting text.
- Old client (including a shipped phone), new Mac host: the old client's connect timeout
  is shorter than a human. If Accept comes after the client gave up, nothing is enrolled
  and the secret is not consumed. The user updates the client; no compatibility shim.

### Part 2: nearby discovery

**Visibility.** One explicit state, `visible` or `hidden`, owned by one object and
driving both the Bonjour advertisement and the listener. A Mac is visible only while all
of these hold: the Settings window is on screen (not closed, minimized or hidden with
the app), the Devices tab is selected, the screen is unlocked, and fewer than ten
minutes have passed since the user last interacted with that pane. Anything else,
including sleep and quit, makes it hidden. The state fails closed: if the state object
is torn down or cannot tell, it is hidden. Going hidden stops advertising, closes the
listener and every open request connection, and fails pending nearby requests. A host
whose Tailcat listener is not up cannot issue an invite, so it does not advertise; the
status row reads "Starting…" until it can.

**What the host says about itself.** The Pair section's first row:

```
● Visible to nearby devices while this pane is open
```

After the ten-minute idle limit: "Not visible to nearby devices" with a **Make Visible**
button. If local-network permission is denied: "Nearby pairing needs Local Network
access" with a button to System Settings.

**Advertisement.** Bonjour service `_graftty-pair._tcp`, TXT record: protocol version,
device ID, display name, device kind, identity-key fingerprint. Nothing else. The
service exists only while visible.

**Looking.** The Devices pane on a Mac and Add Host on the phone browse for that service
and list what they find under **Nearby**, each with a Connect button. Hosts already
saved are listed as already added, with no button. Empty state:

```
Looking for hosts on this network…
To find a Mac, open Settings → Devices on it and keep it open.
```

A Mac that opens Devices only to look is also visible while it looks. That keeps one
rule ("this pane open means visible") and the status row says so.

**The request.** The device opens one TCP connection to the advertised port and exchanges
length-prefixed JSON messages, each capped at 4 KB, the connection capped at five
minutes:

1. Device → host: protocol version, device ID, name, kind, identity public key, a fresh
   key-agreement public key, and a SHA-256 commitment to a random 16-byte nonce.
2. Host → device: the host's identity public key and a SHA-256 commitment to its own
   random 16-byte nonce.
3. Device → host: the device's nonce. The host checks it against the commitment, derives
   the code and queues the request, so the prompt exists from this point.
4. Host → device: the host's nonce. The device checks it against the commitment.
5. Both sides derive a six-digit code (HKDF-SHA256) over every field of messages 1–4.
6. Host → device, after the user decides: `declined`, or `accepted` with a payload.

Both sides commit before either reveals, so neither can pick its nonce after seeing the
other's, and neither learns the code until the host has already queued the request.
Someone relaying between the two therefore has one chance in a million per attempt of
making both screens match, and cannot test an attempt without it reaching the host's
queue. To make that bound real, **three nearby requests that reach step 3 and do not end
in Accept turn nearby pairing off** until the user clicks Make Visible again; the status
row says why. A code derived from the keys alone could be forged by generating keys
until one fits, and a protocol where the host revealed first could be searched silently.

The device also compares the host key with the advertised fingerprint. That only filters
mistakes: the record can be copied by anyone. What protects the device is the code the
user compares and the host-key pin when it redeems.

**On Accept.** The host issues an ordinary one-time invite that is bound to the
requesting device's identity key and marked already approved, seals it to the device's
key-agreement key (X25519 + HKDF + ChaChaPoly from CryptoKit / swift-crypto), and sends
it as the payload. The device opens it and redeems it through the normal invite path
over Tailcat. Because the invite is marked approved for exactly that key and device ID,
redemption enrolls without a second prompt; presented by any other key or device ID it
is refused. It is valid for two minutes and redeems whether or not the pane is still
visible, since the user has already accepted. The device appears in "Can connect to
this Mac" when redemption succeeds, not at Accept. The device
pins the host key from message 2, saves the host and connects. This is the only moment
the Tailcat address crosses the LAN, and it is encrypted to a key covered by the code
the user just compared.

**Limits on strangers.** Before Accept a stranger can reach: the Bonjour record, a TCP
accept, and the parser for messages 1 and 3. A connection that has not sent message 3
within ten seconds is closed. Nothing in that code touches terminals,
files, trust stores or the Tailcat listener. One nearby request is shown at a time; a
declined device key and its source address are ignored until the host next becomes
visible; malformed or oversized input closes the connection; at most eight connections
are open at once.

**Platform declarations.** Add `_graftty-pair._tcp` to `NSBonjourServices` in
`scripts/bundle.sh`'s Info.plist and GrafttyMobile's Info.plist. Both already carry
`NSLocalNetworkUsageDescription`. The phone's Nearby section shows the permission
message and a Settings link when Local Network access is denied.

## Calls made by the designer

Not decided by the user; change them freely.

- Option B, and the nearby flow ending in a sealed, pre-approved invite rather than its
  own enrollment mechanism.
- **An invite needs the host's Devices pane open to be accepted.** Shown to the user in
  the flow sketch; not explicitly confirmed.
- **Pairing with a Mac nobody is at is no longer possible.** It follows from "Accept on
  the host"; the user was told and did not object, but did not say so in words.
- Runners keep enrolling on the invite secret alone.
- The invite secret stays, as proof a request was expected and as input to its code.
- Decline consumes an invite; timeout and a closed pane do not.
- The numbers: six-digit code, two-minute approval wait, ten-minute idle limit, four
  queued requests, eight connections, 4 KB messages, three failed nearby requests before
  nearby pairing turns itself off.
- One pending request per invite secret; declining a stranger's request spends the
  invite.
- The enrollment token gains a nonce.
- The phone keeps its screen awake while waiting and does not survive backgrounding.
- A Mac that is looking is also visible.
- No shim for old clients against a new host.

## Constraints

- RED/GREEN with `@spec` requirements for every behavior above; no literal quotes in
  spec titles; regenerate `SPECS.md`.
- The request listener and message parsing live in a module that compiles and is tested
  on Linux where no Apple-only API is needed; Bonjour and UI are Apple-only.
- Timeouts on SSH paths must not rely on `scheduleTask` firing on the SSH event loop
  (see `ReplyDeadline`); use the existing deadline helper.
- Update `docs/remote-macs.md` (pairing and trust sections) and the mobile Add Host copy.
- The settings redesign (PR #928) lands first; this builds on its Devices pane.

## Left to the builder

- Type and file layout, and how the pending-request queue is injected for tests.
- The exact byte layout of the HKDF inputs and the sealed payload.
- How "the user last interacted with the pane" is detected.
- Whether the invite sign-in can report "pane not open" distinctly (an SSH auth banner
  would do it); if so, split the combined client message.
- Spec ID numbering.

## Part 1 as built

Review of the implementation tightened Part 1 beyond the text above. Where
they differ, this section and the `REMOTE-34.x` specs are current.

- Accept has no keyboard shortcut and is off for one second after a request's
  sheet appears. Only the shown request can be accepted (REMOTE-34.14).
- The pane counts as shown only while the Devices tab is selected and its
  view is in a window and not hidden. A lock state that cannot be read counts
  as locked (REMOTE-34.19).
- Only a person's own action restarts the ten-minute idle limit. A request
  ending does not, and when a shown request ends unanswered past the limit
  the waiting requests are refused (REMOTE-34.16).
- An invite sign-in is refused at once while the pane is not accepting, so
  the 150-second wait is given only to a connection whose request can be
  shown, and only once per connection (REMOTE-34.13).
- One sign-in per connection may wait for approval (REMOTE-34.17).
- Once the requesting connection ends, nothing is enrolled, even if Accept is
  clicked afterwards, and the invite stays usable (REMOTE-34.12). Cancelling
  on the device ends its connection (REMOTE-34.18).
- The requesting device's name is shown as one short line (REMOTE-34.15).
- Compatibility: a client older than this change sends no nonce and is
  refused by an updated Mac host. An updated client can still pair with an
  older Mac host, which enrolls on the invite alone as before.

## Part 2 as built

Where this differs from "Part 2: nearby discovery" above, this section and
the `REMOTE-35.x` specs are current.

- The strike count is cleared only by Make Visible. Closing and reopening
  the pane clears the declined devices, not the strikes. A request still
  waiting counts toward the limit, so three connections at once buy no more
  guesses than three in a row (REMOTE-35.7).
- Closing the pane while a nearby request is shown counts as a strike, since
  that request reached the code and did not end in Accept.
- A request refused by the limits is closed before message 4, so the device
  never learns a code for it.
- The device reports a closed connection as "not taking requests" before the
  code is shown and "did not accept" after; it cannot tell why the Mac hung up.
- The Mac looks for other hosts only while it is itself visible.
- An approved invite is spent only by the key and device ID it was issued
  for; the ordinary redeem and outstanding checks do not see it (REMOTE-35.6).
- Redeeming the approved invite shows no second code (REMOTE-35.18).
- A nearby request from a device ID already trusted with another key is
  shown like any other and fails at redemption; the listener reads no trust
  store before Accept.
- How macOS and iOS report a refused Local Network permission to Bonjour is
  taken from Apple's documentation (a policy-denied DNS error in the waiting
  state) and has not been observed on a device.
- The code and the seal cover the decoded fields of the four messages in a
  fixed order, not the bytes received. JSON has many encodings of one
  message, and the sender of message 4 knows both nonces, so a code over raw
  bytes could be steered (REMOTE-35.19).
- A device ID advertised with more than one key fingerprint is not listed
  (REMOTE-35.20).
- Accept takes effect in the same turn as the click, so hiding the pane a
  moment later does not lose it. An Accept that cannot be answered counts as
  a strike; a request refused before message 4 does not.
- The listener retries if it cannot start, and the status row reads
  "Starting…" until it is listening. The device gives up on a silent host
  after 15 seconds before the code and 150 seconds after.
- The device asks the person there to confirm the code (**Codes Match**)
  before it redeems the invite, because a host can accept by itself: any
  machine on the network could advertise a familiar name and be saved
  otherwise (REMOTE-35.24). Leaving the screen counts as a no.
