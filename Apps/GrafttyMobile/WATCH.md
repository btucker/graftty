# Run Graftty on Apple Watch

1. Install GrafttyMobile on your iPhone and pair a Mac from the Hosts screen.
2. In Hosts, turn on **Enable Apple Watch**. This lets your paired watch view
   requests and send answers while the iPhone app is in the background.
3. Install Graftty on the paired Apple Watch, then open **Needs you**.
4. Select a worktree. Open **Context** for background, choose a suggested answer,
   or use **Your reply** and **Send reply**. The watch shows **Sent to agent**
   after the Mac accepts the answer.
5. Open **View terminal** from a question, or **Terminals** from the inbox to
   browse all running panes, including worktrees without pending questions.

The terminal shows actual rendered text and the last 200 lines of history,
up to 24 KB. Output refreshes every three seconds after the previous request
finishes while the terminal page is active. Scroll with the Digital Crown.
Open the terminal's options to change the font size, turn line wrapping or
follow-output mode off, pause updates, or refresh once. Pausing and turning off
follow-output mode lets you read earlier output without jumping to the bottom.

Terminal viewing is read-only and preserves the host terminal's dimensions.
It does not send keystrokes or take display control. Terminal colors and cursor
animation are not carried in the text view. Update Graftty on the host Mac as
well as the iPhone and watch to use the terminal-reading API.

Use **Refresh** to fetch current requests. The Watch prefers the iPhone when reachable. Pane title changes alone are not pushed to the watch; a refresh brings current titles. If a Mac is
unavailable, its last known requests stay visible and the watch names the
unavailable Mac. Answers are checked against a fresh host snapshot and the
original question. A changed or cleared question cannot receive the old reply.

Permission prompts and their terminal context are visible, but answering a
harness permission prompt requires the terminal on iPhone or Mac. Phone mode requires a reachable paired iPhone. For Wi-Fi or cellular without the phone, set up direct access below.
Background updates depend on iOS and WatchConnectivity delivery, so they are
not a continuous feed while the iPhone app is suspended.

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

### Configure the Mac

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
   Graftty opens no Watch listener by default. It does not provision DNS,
   certificates, a tunnel or a hosted relay.
4. Enable Apple Watch on the iPhone. Open Graftty on the Watch and keep it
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
`scripts/swiftpm test -j 1 --filter 'WatchDirectTests|WatchHostTests'`. The
loopback test uses an ephemeral port and synthetic data. It does not verify
external TLS, cellular reachability or WatchConnectivity delivery.
