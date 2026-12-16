# Watch activity and battery checks

The Series 11 report concerns 0.9.8 (101.00.01), tested here from `f02364b93`.
The fixture reproduced avoidable WatchConnectivity calls and local work.
It cannot establish the cause of a particular day's drain. No physical Watch
was used, and a context update call need not produce a transfer or a wake.

## What changed

The earlier iPhone fix in `c7e98f3f2` addressed renderer activity and connection
lifecycle. The Watch viewer displays text and has no Ghostty display link.
The Watch fix in `83441dff4` already filters pane titles and update times on
feed changes. That filter held in this test. Session activation could still
republish an equivalent context, even with Watch access off.

The phone now checks its last application context on activation. A new
question, a changed reply target or a missing context still gets through.
The Watch waits for activation and pending delivery events with a single
15-second timeout. It only persists an accepted change. Automatic reads
depend on scene activity, display luminance and reachability. The inbox has
no periodic fetch. A successful refresh suppresses another automatic fetch
for 15 seconds from completion. Manual actions and pushed snapshots bypass it.

## Activity comparison

Both runs used a local Swift fixture with synthetic snapshots, a fake session
and an in-memory defaults store. It exercised the Watch connection, the phone's
activation and publication methods, and the terminal loop with simulated view
inputs. The fixture drove the scene and reachability transitions directly.
It did not run SwiftUI, Bluetooth, a real phone relay or a host. Counts below
are calls at the app boundary, including attempts that fail immediately.

| Scenario | Unit | f02364b93 | Changed |
| --- | --- | ---: | ---: |
| Ten phone activations, initially empty context | Context updates | 10 | 1 |
| Ten phone activations after disabling access | Context updates | 10 | 1 |
| 60 title-only changes, then one question | Context updates | 0 then 1 | 0 then 1 |
| Same snapshot at activation, delegate delivery and background completion | Cache writes | 3 | 1 |
| Background content pending for about 0.95 s | Timed polling sleeps | 9–10 | 0 |
| Same background delivery | Interactive requests | 0 | 0 |
| Fresh inbox, then five seconds idle | Fetches | 1 then 0 | 1 then 0 |
| Ten quick active/inactive cycles within 15 s | Fetches | 10 | 1 |
| Manual refresh during that interval | Fetches | 1 | 1 |
| Answer a current question | Submissions | 1 | 1 |
| Open disconnected, then reconnect while active | Fetch attempts | 1 then 0 | 0 then 1 |
| Ten disconnected raises | Fetch attempts | 10 | 0 |
| Terminal inactive or in background | Reads per minute | 0 | 0 |
| Terminal active with reduced luminance | Reads per minute | 20 | 0 |
| Terminal active with unreachable phone | Attempts per minute | 20 | 0 |
| Reachable phone returning host errors | Reads per minute | 20 | 5 |
| Unchanging terminal | Reads per minute | 20 | 11 |
| Continuously changing terminal | Reads per minute | 20 | 20 |

The terminal clock advanced by each requested sleep from 0 up to, but
excluding, 60 seconds. Immediate responses remove network latency. The
reduced-luminance case deliberately holds the scene active to isolate the
display check. A wrist drop that also makes the scene inactive already
stopped the old loop. Background cancellation and two simultaneous waiters
also completed. Run `scripts/swiftpm test -j 1 --test-product GrafttyWatchKitTests --filter GrafttyWatchKitTests`
for the model regressions, including the refresh boundary, failure recovery,
in-flight guards, unchanged frames and response validation.

## Compare on a Series 11

1. Use the same paired Watch and phone, host revision, test accounts and
   synthetic worktrees throughout. Compare matched Release builds of both
   apps from the baseline and the candidate. Record the commits, OS versions,
   Watch battery health, starting charge, Always On, wake duration, brightness,
   Low Power Mode, background refresh, radio conditions and notification load.
   Keep those conditions fixed. Let setup and syncing finish before each run.
2. Alternate build order across matched days, for example A–B then B–A.
   Start in the same charge range, off the charger, without a debugger.
   Repeat an idle block of at least four hours with the Watch app closed.
   Run separate blocks with the phone app foregrounded on animating panes
   and with the phone locked. Add a matched block with Watch access off
   to estimate ordinary background drain. Record unexpected workouts, calls,
   updates or loss of coverage and repeat disrupted blocks.
3. In shorter matched sessions, repeat a fixed script. Open the inbox, raise
   and lower the wrist ten times, leave the terminal wrist-down, disconnect
   and reconnect the phone, then compare static and changing terminal output.
   Record actual screen-on time. Introduce a question during the cooldown,
   refresh manually, answer once and confirm exactly one host receipt.
   Time question-to-display, reply-to-acknowledgement and reconnect-to-refresh.
   Verify that pausing, opening options and leaving the terminal stop reads.
4. Record start and end charge and elapsed time separately for both devices.
   Compare Watch percentage points lost per hour within each matched pair,
   alongside the range across repeats. Treat changes within normal variation
   or charge-meter rounding as inconclusive. Collect separate instrumented
   device traces for CPU time, wakeups and communication where available.
   Keep those traces separate from untethered battery runs. Check that savings
   repeat without missed questions, duplicate replies or slower live output.
