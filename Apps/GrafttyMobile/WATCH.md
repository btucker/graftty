# Run Graftty on Apple Watch

1. Install GrafttyMobile on your iPhone and pair a Mac from the Hosts screen.
2. In Hosts, turn on **Enable Apple Watch**. This lets your paired watch view
   requests and send answers while the iPhone app is in the background.
3. Install Graftty on the paired Apple Watch and open the **Inbox**.
4. Tap a question. Tap the context preview for the full text. Tap a choice
   to send it immediately, or type or dictate into **Your reply** and tap
   **Send reply**. The star marks the suggested choice.
5. After the host accepts the answer, the watch shows **Sent to agent**.
   Tap **Next question** to continue or go back to the inbox.
6. Tap **View terminal** from a question or scroll down to **Terminals**
   in the inbox to browse all running panes.

The inbox groups questions by project and Mac, with choices first.
The count includes current questions you can answer on the watch.
Tap the inbox title to filter by **Quick**, **Reply**, or **Terminal**.
Select **All** to return to the full list.

**Older** collects questions at least six hours old. Tap **Show** to
expand it. **Terminal only** prompts require input on iPhone or Mac.
**Notices** are read-only. These sections do not add to the inbox count.

The watch uses the worktree icon and color wash from Graftty. When space
is tight, questions and terminal links take priority over artwork. A
drawing may appear as its emoji while the phone loads it or when the
thumbnail does not fit.

The terminal shows actual rendered text and the last 200 lines of history,
up to 24 KB. Changing output refreshes three seconds after each request
finishes. After two unchanged reads the delay grows to six seconds. A failed
read waits twelve seconds before retrying. Automatic reads stop when the page
is inactive, the display dims, or the phone is unreachable. Direct access
loads one snapshot when the terminal opens. Use **Refresh now** to read it
again. Scroll with the Digital Crown.
Open the terminal's options to change the font size, turn line wrapping or
follow-output mode off, pause updates, or refresh once. Pausing and turning off
follow-output mode lets you read earlier output without jumping to the bottom.

Terminal viewing is read-only and preserves the host terminal's dimensions.
It does not send keystrokes or take display control. Terminal colors and cursor
animation are not carried in the text view. Update Graftty on the host Mac as
well as the iPhone and watch to use the terminal-reading API.

Use **Refresh** to fetch current requests. The Watch prefers a reachable
iPhone. A quick wrist raise within 15 seconds of a successful inbox refresh
reuses that result. Incoming questions, manual refreshes and replies bypass
this delay. Pane title changes alone are not pushed to the Watch. A refresh
brings current titles. If a Mac is
unavailable, its last known requests stay visible and the watch names the
unavailable Mac. Answers are checked against a fresh host snapshot and the
original question. A changed or cleared question cannot receive the old reply.

Permission prompts and their terminal context are visible, but answering a
harness permission prompt requires the terminal on iPhone or Mac. Phone mode requires a reachable paired iPhone. For Wi-Fi or cellular without the phone, set up direct access below.
Background updates depend on iOS and WatchConnectivity delivery, so they are
not a continuous feed while the iPhone app is suspended.

See [Watch activity and battery checks](WATCH-ENERGY.md) for the measured
request counts and a comparison plan for a physical Watch.

## Build and inspect the watch app

Use Xcode with the iOS and watchOS SDKs installed. The minimum watch version is
watchOS 10. The watch target uses `GrafttyWatchKit`, which has no terminal,
WebRTC, or SSH dependencies.

```sh
scripts/deps prepare --platforms macos,ios
xcodegen generate --spec Apps/GrafttyMobile/project.yml
xcodebuild -project Apps/GrafttyMobile/GrafttyMobile.xcodeproj \
	-scheme GrafttyWatch -destination 'generic/platform=watchOS Simulator' \
	CODE_SIGNING_ALLOWED=NO build
scripts/swiftpm test --filter WatchInboxTests
```

Build the `GrafttyMobile` scheme to embed the watch app in the phone app. Run
`WatchAttentionProjectionTests` in the iPhone simulator to verify the phone's
question routing and stale-answer checks.

For UI inspection, Debug watch builds accept `--watch-preview` for a synthetic
inbox and `--watch-preview --watch-preview-question` for its first question.
Use `--watch-preview --watch-preview-reply` for a free-text question.
Use `--watch-preview --watch-preview-filters` to inspect the filter counts.
Use `--watch-preview --watch-preview-terminal` to open the terminal viewer directly.
These launch arguments use local sample data, terminal output, and simulated replies.

Watch snapshots fit within a 48 KB payload. If more requests are available than
fit, the watch reports how many remain on the iPhone.

The relay uses [`WCSession` application context and interactive messages](https://developer.apple.com/documentation/watchconnectivity/wcsession).
The foreground phone and watch requests share authenticated host connections.
Connections close when neither the unlocked foreground app nor any watch
request needs them. Turning off **Enable Apple Watch** cancels watch work,
leaves foreground connections available, and sends an empty, disabled snapshot.

## Direct access over Watch Wi-Fi or cellular

This opt-in prototype needs an awake Mac running Graftty and an HTTPS address
the Watch can reach. The iPhone is required for enrollment. The Watch can then
refresh questions, send answers and read terminal snapshots for that Mac's
local worktrees. Enroll each Mac separately. Downstream hosts and Linux runners
still need the phone.

### Configure the Mac with graftty-server

Sign in under **Devices** on the Mac using a graftty-server notification relay
that supports Watch routes. Leave `GRAFTTY_WATCH_URL` unset. No Watch endpoint
starts until a paired iPhone explicitly requests setup. The phone and Watch
do not need a relay account or a VPN for this route.

This feature needs the Watch-enabled Worker and a separate Go gateway running
behind an authenticated HTTPS origin. See `docs/watch-relay.md` in
graftty-server for configuration, including `WATCH_GATEWAY_ORIGIN` and the
shared service secret `WATCH_GATEWAY_SECRET`. The app does not deploy either
service. Use one gateway instance or route both calls to the same instance.
The gateway needs access to Tailscale's public DERP map and relays. Disable
logging of request bodies, credentials and routing headers on both services.

- At setup, the Mac creates a temporary Watch-only Tailcat identity and sends
  `POST /v1/watch/routes` using its existing Mac device credential. Registration
  contains that address, a random route, grant ID and expiry. The address
  contains a transport key. It grants no SSH access. The Mac requires HTTP 204.
- On demand the Watch sends `POST /watch/v1` over HTTPS with the grant ID in
  `X-Graftty-Grant`, a 64-character random hex token in `X-Graftty-Route` and a
  sealed binary body. The gateway opens a fresh Tailcat TCP stream to the
  dedicated listener on virtual port 8769 for one HTTP/1.1 request. The Mac
  keeps a Tailcat listener and underlying DERP connection available while
  enrolled so it can receive calls behind NAT. No application stream stays
  open and neither app polls the gateway. The pinned Tailcat library can
  retain peer state for each gateway call until the listener closes.
- The services can see routing and registration metadata, timing and sizes.
  They cannot decrypt inboxes, replies or terminal snapshots. The trusted
  iPhone handles the payload key during setup. The Mac holds the grant in
  memory. Signing out on the Mac cancels relayed access. A gateway restart
  loses the in-memory route and requires setup again. Revocation takes
  effect on the Mac independently of the gateway. Old routes count toward
  the eight-route limit per Mac until expiry, even after revocation.

### Alternative self-hosted HTTPS endpoint

1. Provide a reverse proxy on the Mac with a DNS name and TLS certificate
   trusted by watchOS. For cellular, the name and proxy must be reachable from
   the internet. For Wi-Fi only, a reachable private HTTPS origin is sufficient.
   The Watch cannot rely on the iPhone's VPN while the phone is away.
2. Forward only `POST /watch/v1` to `http://127.0.0.1:8769/watch/v1`. Preserve
   `Content-Type: application/octet-stream`, `X-Graftty-Grant` and the binary
   body. Disable caching, redirects, retries and request logging. Limit request
   bodies to 61,000 bytes and apply rate limits. Keep the main Graftty web
   server and control socket private.
3. Launch the updated Mac app with `GRAFTTY_WATCH_URL` set to the full address,
   for example `https://watch.example.org/watch/v1`. To change the loopback
   port set `GRAFTTY_WATCH_PORT` to the same port used by your proxy.
   This setting overrides the hosted relay and enables the loopback listener.

### Enroll with either configuration

Enable Apple Watch on the iPhone. Open Graftty on the Watch and keep it
open while you tap **Set up direct access** for this Mac in **Hosts**.
Check the confirmation and expiry. Repeat setup after 24 hours, after
restarting the Mac app or to replace a previous Watch grant.

The Mac issues a random key over the paired iPhone's authenticated management
channel. Only an interactive WatchConnectivity message carries it to the
Watch's device-only Keychain. Application context carries grant IDs only.
Requests and responses use authenticated encryption with per-request IDs.
The Mac checks time, replay, current pairing, fingerprint, pairing date,
terminal control and worktree management before serving the request. It checks
the live question, occurrence and asking pane before delivery. A repeated
submission of the same answer cannot type it twice while that occurrence
remains pending. An uncertain send never automatically switches routes.

Turning off **Enable Apple Watch** or forgetting a Mac withdraws access on the
Watch when it receives the phone update. The phone also requests revocation on
an existing Mac connection. If neither device receives that update, a grant
can remain valid until expiry. To stop access immediately, remove the iPhone
from the Mac's paired devices or restart Graftty on the Mac.

### Verify without the phone

Follow [Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)
on a physical Watch. Turn off Wi-Fi and Bluetooth in the iPhone's **Settings**.
Check **Refresh** on Watch Wi-Fi, then with only Watch cellular. Open a terminal
and use **Refresh now** for another read. Direct mode uses on-demand HTTPS
with no continuous terminal stream, background polling or direct APNs delivery.
An offline refresh keeps cached content. If the Mac changed a question, the
old answer must fail. After a lost acknowledgement, refresh before retrying.
Restore the phone radios and confirm the phone route resumes.

For an isolated check without a proxy or devices, run
`scripts/swiftpm test -j 1 --filter 'WatchDirectTests|WatchHostTests|PushRelayClientTests'`. The
tests use a synthetic relay registration, a local socket pair and an ephemeral
loopback port. They do not verify external TLS, public DERP connectivity,
cellular reachability or WatchConnectivity delivery.
