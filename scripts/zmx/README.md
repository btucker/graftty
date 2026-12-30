# Graftty zmx patch

`UPSTREAM_COMMIT` pins the source revision built by `scripts/zmx/build.sh`, and
`deps/zig/VERSION` pins the compiler that must build it. `GRAFTTY_REVISION` is the
`grafttyN` suffix of the vendored version on macOS and Linux; increment it
whenever a patch change alters daemon or client behavior. The pin is the upstream
v1.0.2 release. Its `build.zig.zon` uses Ghostty
`53e55147bbbb0157672dac0228aa7744e881f1fa`, the same engine as Graftty's
libghostty-spm build.
`graftty.patch` applies to that exact source revision, followed by
`paging.patch`. `graftty.patch` carries these downstream changes:

- keep zmx's legacy wire framing. Upstream 1.0 replaced the packed
  `{tag, len}` header with an aligned header carrying a protocol version,
  assigned tag 22 to `Capture`, and in 1.0.2 assigned tag 23 to `Tail`. Running
  daemons from every earlier Graftty release, down to the 0.5 floor, parse only
  the packed header, and Graftty 0.7+ daemons use tag 22 for `Snapshot`, tag 23
  for `Capabilities`, tag 24 for `PixelSize`, and tag 25 for `Tail`. App
  upgrades do not restart those daemons, so Graftty keeps the packed header,
  tag 22 `Snapshot`, tag 23 `Capabilities`, tag 24 `PixelSize`, and tag 25
  `Tail`, and moves `Capture` to tag 33 (`zmx history --screen/--scrollback`
  against an older daemon is unsupported). `Info` keeps upstream's
  `protocol_version` byte in what was trailing padding, which older readers
  ignore;
- carry the experimental snapshot transport (`snapshot.zig`) that upstream
  never merged, forward-ported from commit `ccf8e9f`. That commit's
  outer-terminal probe (`probe.zig`) is left out because Graftty never runs it
  (see below);
- build the daemon's ghostty-vt without Kitty graphics. The 53e55147 snapshot
  encoder adds optional Kitty image records, and the decoders in running
  clients (8af6897c-era zmx clients, older iOS renderers) reject unknown
  records, so a session showing an image replayed as a blank screen. Clients
  still render images from live bytes; reattach replay omits them, as every
  earlier release did;
- export the initial snapshot before the Init resize. Upstream 1.0 resizes to
  the leader's grid before serializing; Graftty keeps a single cut so the
  snapshot's grid is the source grid that `--replay-grid` reports;
- explicitly unblock `SIGWINCH` before installing the attach client's wake
  handler (upstream 1.0.2 now restores prior `SIGWINCH`/`SIGTERM`/`SIGHUP`/
  `SIGINT` handlers via `WakeHandler.restore()` when the client loop exits,
  superseding Graftty's earlier `restoreDefaultHandlers()` patch);
- negotiate the experimental Ghostty snapshot transport without breaking
  running daemons from older Graftty releases. Snapshot-capable clients
  advertise support before the frozen 4-byte `Init`; a new daemon sends a
  binary `Snapshot` only to those clients and serializes VT output for older
  clients. An attach client does not receive live PTY broadcasts (`.Output` or
  `.TaskComplete`) until its initial replay is queued, so bytes already
  represented by the snapshot are not sent twice. The daemon advertises
  snapshot support as soon as it accepts a socket, so a delayed attach can
  ignore output emitted while it temporarily resembles a legacy Tail client.
  Output (and `.TaskComplete`) for a Tail client is buffered during
  classification and replayed once the client subscribes; the buffer is
  capped at 1 MiB and released after classification. Raw snapshot mode
  receives an initial snapshot even for a newly created session, suppresses
  the human-readable creation diagnostic, and keeps forwarding subsequent
  live bytes. A failed raw snapshot export rejects only that client and leaves
  the durable session running;
- track unfinished UTF-8 and VT parser state across the snapshot cut. Snapshot
  export is atomic, and regular clients replay the decoded continuation after
  restoring terminal state so a sequence split across PTY reads remains valid;
- validate the `GHOSTSNP` envelope carried by upstream's tag 22 `Snapshot`
  frame. Snapshot mode puts stdout into raw mode independently from stdin so
  a PTY output line discipline cannot rewrite binary bytes;
- skip the experimental outer-terminal probe and client seed snapshot. The
  probe can consume keystrokes entered immediately after attach, while a
  no-probe seed contains default colors rather than Graftty's actual surface
  state and must not replace the user's theme;
- retain libghostty 1.4's default 50 MB scrollback page budget, with a
  separate high line ceiling. Ghostty counts page allocations rather than
  text, so the earlier 10 MB budget kept only about 7,000 rows of a
  156-column session and reattached panes stopped there. Upstream 1.0 instead
  caps scrollback at 10,000 lines with no byte budget, which drops roughly the
  oldest half of the 20,000-line session that TERM-12.47 restores. The 50 MB
  budget ships in `graftty8`; existing daemons keep 10 MB until their sessions
  restart;
- preserve zmx's legacy 4-byte `Resize` message while negotiating a separate
  pixel-size extension. The new protocol also bridges the directional tag
  18/19 shapes used by Graftty 0.6 so N-1 pixel-only resizes keep working, and
  continues to accept the pinned upstream snapshot client's 8-byte resize;
- treat a client that has not yet sent `PixelSize` as carrying *unknown*
  pixel dimensions: its Init/Resize winsize writes preserve the session PTY's
  current pixel fields instead of substituting zeros (ZMX-9.4). Substituted
  zeros made every unchanged-size reattach a real winsize change—the kernel
  raises `SIGWINCH` on any field change, pixels included—so the session shell
  repainted its prompt over the replayed screen on every Graftty LRU
  rehydration;
- skip upstream's forced `SIGWINCH` after an unchanged-size reattach. A real
  size change still raises `SIGWINCH` through `TIOCSWINSZ`, while a same-size
  attach remains a kernel no-op and cannot repaint a duplicate prompt over the
  replayed screen (ZMX-9.4).

The extensions are deliberately asymmetric for rolling app upgrades. A new
client advertises snapshot support before its legacy `Init`, while a new daemon
advertises pixel-size support after a valid `Init`. A new client sends
`PixelSize` only after the daemon advertisement and immediately before the
legacy `Resize`. Consequently:

- old daemons ignore the new capability advertisement, then process the
  unchanged `Init` payload;
- old clients receive the existing VT replay instead of a binary snapshot;
- the committed N-1 client and daemon negotiate pixel sizes through their
  former tag values, disambiguated by message direction and payload shape;
- every combination continues to use the unchanged row/column payload.

`zmx attach --snapshot` exposes the raw `GHOSTSNP` stream for hosts that can
import it directly. Regular attaches decode the snapshot in the zmx client,
consume all history pages, serialize the result to VT, and send that VT through
Graftty's current libghostty surface API. This PR adopts and hardens the
transport, but demand-loaded scrollback still requires a libghostty surface
snapshot-import bridge.

Paged attachments keep each encoded PAGE record, including its codec header
and checksum, within 256 KiB. Dense wide-character rows can make one native
page exceed that transport budget. The daemon sends its newest whole rows
first and keeps the unsent prefix for subsequent ordinals. Retries return
identical bytes and completion metadata. A row that cannot fit by itself
returns a host page-size refusal without advancing the cursor. Client memory
limits remain separate and unchanged.

This behavior ships in `graftty7`. Existing daemon processes keep their old
export behavior until their sessions are deliberately restarted. A new client
labels an old daemon's oversized-page refusal as a transfer limit, rather than
client memory exhaustion. Upgrading the app does not restart active sessions.

Starting with `graftty9`, height-only resizes within the current screen's backing
pages preserve pending history checkpoints, including resizes caused by a new
client attaching. These changes preserve row widths, so older pages remain
compatible. A height increase that exposes older backing pages still expires
checkpoints because live screen edits could change unsent rows. Width changes
also expire checkpoints, even if the terminal later returns to its original
width. History clearing, screen replacement, and pruning still reject discarded
pages. Existing daemon processes keep their previous resize behavior until their
sessions restart.

`zmx attach --replay-grid` is the host's legacy VT bridge mode. It prefixes
stdout with `GFTGRID1`, then two little-endian u16 fields for columns and rows,
before any clear-screen or replay bytes. The dimensions come from the decoded
snapshot, so a new client works with an already-running snapshot-capable
daemon. The host strips this one-time header and reports the source grid before
delivering bytes. Subsequent application output is never scanned for headers.
Stdout is raw even when stdin uses a separate PTY. This mode cannot be combined
with `--snapshot`, and a session-switch request ends the named attachment.

Pre-snapshot daemons send VT without dimensions. The client marks their grid
as `0,0`, and the host retains its previous outer-PTY polling fallback for
compatibility. That fallback cannot establish the replay's source grid.
Snapshot-capable attachments never replace the replay grid with the outer PTY
size. Ongoing owner resize events come from Graftty's ownership protocol;
legacy zmx daemons do not broadcast those dimensions to regular followers.

`paging.patch` carries paged history. Its codec stays
`ghostty-8af6897c-paging-1`, matching `PagedTerminalLimits.codec`: the PAGE
layout is unchanged from Ghostty 8af6897c through 53e55147, so running
graftty7+ daemons and this build serve the same paged clients. A codec change
needs a new name here, in `PagedTerminalLimits.codec`, and in the
libghostty-spm recipe, plus a negotiated capability so hosts can tell older
daemons apart before they attach.

Upstream fixes from zmx 0.8 through 1.0.2 are part of the base, including
query replies that no longer take leadership, unread input on hangup, cursor
style replay, the SGR reset before the attach clear, the `printEnv` double
free, the dangling-symlink loop, terminal restore on SIGHUP/SIGTERM/SIGINT
(ZMX-9.9), streaming `zmx write` after leaving canonical mode (including empty
files), stopping OSC 133;A `redraw=0` prompt-mark rewriting, output-subscription
gating for `.Output`/`.TaskComplete`, restoring prior signal handlers on client
loop exit and leaving raw mode on session switch, clearing `--labels`/command across session switches,
command-echo suppression across partial reads, preserving caller-owned
`socket_path` on daemon shutdown, empty `TERM` fallback to `xterm-256color`,
and `/dev/tty` `ENXIO` handling. These ship in `graftty12`.

`LEGACY_GRAFTTY_COMMIT` and `LEGACY_ZMX_SHA256` identify the immutable 0.5
binary that remains the rolling-upgrade compatibility floor.

`scripts/deps prepare zmx` builds the universal macOS binary from these pins
with `scripts/zmx/build.sh` and links it into `.deps/zmx/`; the app bundle and
the tests use that copy, and Linux builds the same pins with
`scripts/linux/build-zmx.sh`. After changing a pin (including
`GRAFTTY_REVISION`) or patch, run `scripts/zmx/verify.sh`. It formats and tests
the patched Zig source, then exercises old/new client-daemon compatibility
against the 0.5 floor and against the zmx shipped in the latest Graftty
release.

zmx's `build.zig.zon` gets translate-c from Codeberg, and translate-c gets
arocc from there. All three scripts build through `zig_build.py`, which fetches
both packages first and uses GitHub copies of the same commits when Codeberg
fails or takes longer than 60 seconds. `GRAFTTY_ZMX_CODEBERG_TIMEOUT` changes
that limit. If a new pin adds a Codeberg dependency, the build prints a
warning; add its GitHub repository to `MIRRORS`. The unit tests are in
`scripts/ci/test_zmx_zig_build.py`.

For a quick check of the compatibility harness's process-lifecycle helpers
without rebuilding zmx, run `python3 scripts/test_zmx_compatibility.py`.

### Shell exit reporting in graftty13

Clients that set capability bit 4 receive a negative signal number in
`PagedEnded` when waitpid reports signal termination. Normal exits retain
their full 0–255 status. Earlier paging clients still receive 128 + signal.
An older daemon cannot prove signal termination, so a bare shell exit always
closes normally there.

For fresh Mac panes, `GRAFTTY_REPORT_SHELL_SIGNAL=1` opts the attach client
into the same report. Only a negative status suppresses the final screen
reset and returns attach code 200. The shell's own `exit 200` still returns
attach code zero.

### Slow terminals in graftty14

A macOS PTY accepts about 1 KiB per write, so `zmx attach` can fall behind a
busy session. Earlier clients then read the whole burst from the daemon and
moved the remaining backlog after every short write, which took quadratic
time: a 100 MB burst took over a minute against a 20 MB/s reader. The client
now moves its backlog only once at least half is written (`output_queue.zig`).
It also stops reading the daemon while more than 256 KiB waits for the
terminal, and keeps sending input meanwhile (ZMX-9.14).

The backlog now waits in the daemon, which is still unbounded. The daemon
drops written bytes the same way, so one slow client does not hold up the
shell and other clients. When the shell exits, the daemon first offers a slow
client's whole backlog to its socket, which keeps up to 8 MB after the daemon
is gone. It then flushes the rest for up to five seconds, or one second
without progress, so the signal report still arrives after the output.

New clients also help sessions started by older releases. Those daemons keep
the quadratic backlog, and can lose the signal report when the shell dies
while the terminal is behind.
