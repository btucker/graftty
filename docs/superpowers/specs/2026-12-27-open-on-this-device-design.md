# Open links on the device you're using

## Why

`graftty open` picks the wrong screen:

- **Phone:** a link opens in Chrome on the host, streamed as images. Opening it
  on the phone takes a manual switch to "Local" every time.
- **Mac driving another Mac:** the link opens on the other Mac's screen.

- **`localhost` links on the phone:** a long-press or a Chat link opens a third
  browser inside Graftty. If its port is busy, the link silently moves to Chrome
  on the host. "Open on mini" takes the same route, so it can open on the phone.

The labels don't help. "Local" says where the browser runs, but a Local
`localhost` page still loads through the host.

## Goals

- A link or file opens on the device that controls the pane.
- It doesn't matter where the link came from: `graftty open`, a terminal link or
  Chat all behave the same.
- Labels name the device whose browser you're using.
- Phone and Mac ship in one PR.
- iPhone, iPad and Mac share as much code as possible: how a link is classified,
  checked, tunneled and labeled. Only showing the page is platform-specific.

## Names

| Today | New |
|---|---|
| Local | the device: **iPhone**, **iPad**, **This Mac** |
| Remote | the host's name, such as **mini** |
| Remote Chrome tabs | **Chrome on mini** |
| (not shown) | **localhost via mini**, only when a page loads through the host |

Actions read "Open on iPhone" and "Open on mini", matching the terminal's
long-press menu. If a host has no name, use "Host". Error messages use the same
names.

## Phone behavior

- `graftty open <url>` opens Safari inside Graftty. The host's Chrome does not
  start, so a one-time sign-in link loads only once.
- These do the same: long-pressing a terminal link and choosing **Open Link**,
  and tapping a `localhost` link in Chat, a question, a report or a preview.
  Chat needs no menu, just a tap. A tap in a terminal still only sets focus and
  the selection.
- Public links in Chat and Open Link keep opening in the phone's browser app.
- For a link found in a terminal or Chat, the host still checks that the server
  belongs to the agent's worktree. `graftty open` needs no such check, as today:
  the request itself approves that one address for the device controlling the
  pane for 15 minutes. This keeps servers outside the worktree's panes, such as
  Docker containers, working.
- **Open on mini** always opens Chrome on the host.
- **Agents reached through another Mac** keep today's isolated in-app page. It
  already runs on the phone, and its isolation is deliberate.
- `localhost` pages and sign-in callbacks keep using the existing tunnel.
- **Done** closes Safari and returns to the terminal.
- **Switching to the host:** Safari's share menu and the pane's Browser menu
  both offer "Open on mini". Apple doesn't allow our own button in Safari's
  toolbar, so this takes two taps.
- **Switching back:** the picker in the host's Chrome view reads "iPhone | mini".
- **If the phone can't open a link**, for example because its port is busy,
  Graftty says why. It also offers "Open on mini" when you control the pane and
  the host could open the link. It can't if the server is gone or the worktree
  can't be found. It never switches by itself.
- Files behave as they do today.
- iPad behaves the same as iPhone. Today, `localhost` links in an iPad pane are
  refused because the pane never learns which worktree it belongs to.

## Mac behavior

When this Mac controls a pane on another Mac:

- **Public links** open in this Mac's default browser.
- **`localhost` links** open in a Chrome window on this Mac that loads the page
  from the host. Clicking a `localhost` link in a remote terminal or Chat already
  works this way. The address stays the same even if this Mac uses that port.
  It needs Google Chrome; without it, Graftty says so.
- **Sign-in links** open in the default browser and need their exact callback port. If it's taken here, Graftty
  says so and names the port to free.
- **Files** download and open in their default app, with the existing 20 MB
  limit, quarantine and block on active content.
- Each request opens once, including after a reconnect. Requests expire after
  15 minutes, as on the phone.

The link opens on the host, as today, when a Mac on that host controls the
pane, nobody does, or the controlling Mac can't receive links. That last case
covers older versions of Graftty and Macs connected through another Mac.

## Safety

- Only the device controlling the pane receives the request, and only for that
  pane.
- Only HTTP(S) links open. Existing document checks still apply to files.
- Port forwards still need the host's port forwarding permission.

## Approaches considered

How a link reaches the controlling Mac:

1. **Reuse the phone's offers (chosen).** The host stores a request addressed to
   one device, and that device fetches it. The Mac adds a watcher for panes it
   controls, and tells the host that it can open links when it attaches. Opening
   may lag by one poll.
2. **Push over the connection.** Faster, but needs a new message type plus its
   own retry and expiry rules.
3. **Have `graftty open` print the link.** Simple, but the user has to click it.

How the phone defaults to itself:

1. **Open Safari without starting the host's Chrome (chosen).**
2. **Keep the Chrome view and switch automatically.** Less code, but every link
   loads twice, which breaks one-time sign-in links.

## Not included

- `graftty open` on Linux runners, where it isn't supported today.
- A setting for the default. We can add one if the switch proves too frequent.
- `graftty preview`, which already opens on the viewer's device.

## Left to the builder

- Exact wording of errors, polling interval and type names.
- Update the affected specs (IOS-12.8, PORTS-5.37, CHROME-2.10, CHROME-2.15 and
  the CHROME-4 group, IOS-11.13, PORTS-5.50, PORTS-5.55 and PORTS-5.57), the `graftty-open` skill and `graftty open --help`.
