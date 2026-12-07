# Mobile agent push delivery

A running Mac publishes agent questions, explicit stop notices, and user
attention pings. Provider permission requests and plan reviews use the same
path. Routine stops and command-finished markers do not publish alerts.

The Mac and phone use the same GitHub account and HTTPS relay origin in
**Attention notifications**. The Mac signs the event with its host pairing
key and encrypts it only for recipient keys signed by a currently paired
iPhone or iPad. The relay returns those signed records in the existing
`hpke_pub` field. The mobile app and its notification service extension
share decryption material through the Keychain. The extension checks the
paired host before showing the event text. A tap verifies current pairing
again and resolves the worktree and pane through the normal biometric gate.

A connected snapshot still updates in-app attention. When a matched relay
account covers the event on both devices, APNs owns the system alert.
Older events and events outside the matched enrollment keep the connected
local delivery path. If a registration update times out, APNs retains the
reserved path until the relay confirms the registration state. A local
fallback could repeat a push already in flight.

## Relay limits

The existing encrypted API uses `POST /v1/devices/register`,
`PATCH /v1/devices/:id`, `GET /v1/status`, and `POST /v1/push`.
The older `/v1/relay` worker sends generic alerts without worktree routes.

The encrypted relay counts pushes per account. Its current free plan can
batch pushes after ten events in a day. A batch summary carries no encrypted
event or pane route, so it cannot substitute for an individual agent alert.
Use a fresh test account below that threshold for the first device check.
The relay's processed response also omits per-device APNs outcomes.

Each deployment targets one APNs environment. A development test for
`com.quotably.graftty` needs a relay configured for that topic and
`https://api.sandbox.push.apple.com`, plus working GitHub OAuth. An App Store
or TestFlight build uses production APNs. The mobile app and
`com.quotably.graftty.notifications` extension both need signing profiles
that permit the shared `com.quotably.graftty.push` Keychain suffix.

## Physical device check

1. Pair the test device with the Mac. Sign in to the approved test relay on
   both devices.
2. Allow notifications on the device. Wait for **Registered with the
   notification relay**.
3. Open a worktree with two panes, then background GrafttyMobile. Trigger an
   agent input request in the pane that was not selected.
4. Confirm that iOS presents one alert. Tap it and confirm that biometrics
   lead to the originating pane.
5. Disconnect and reconnect. Confirm that the same request does not produce
   a second system alert.
6. Trigger a distinct stop notice and a user attention ping. Repeat on the
   second mobile form factor when it is reachable.

An APNs HTTP response confirms Apple accepted the request. Physical delivery,
tap routing, and duplicate presentation each require a separate observation.
