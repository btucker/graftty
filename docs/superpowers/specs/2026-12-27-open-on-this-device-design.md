# Open links on the device you're using

## Why

`graftty open` picks the wrong screen:

- **Phone:** a link opens in Chrome on the host, streamed as images. Opening it
  on the phone takes a manual switch to "Local" every time.
- **Mac driving another Mac:** the link opens on the other Mac's screen.

The labels don't help. "Local" says where the browser runs, but a Local
`localhost` page still loads through the host.

## Goals

- A link or file opens on the device that controls the pane.
- Labels name the device whose browser you're using.
- Phone and Mac ship in one PR.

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
- Tapping a link in the terminal does the same. Agent links keep their
  current behavior.
- `localhost` pages and sign-in callbacks keep using the existing tunnel.
- **Done** closes Safari and returns to the terminal.
- **Switching to the host:** Safari's share menu and the pane's Browser menu
  both offer "Open on mini". Apple doesn't allow our own button in Safari's
  toolbar, so this takes two taps.
- **Switching back:** the picker in the host's Chrome view reads "iPhone | mini".
- **If the phone can't open a link:** Graftty says why and offers "Open on mini".
  It never switches by itself.
- Files behave as they do today.

## Mac behavior

When this Mac controls a pane on another Mac:

- **Public links** open in this Mac's default browser.
- **`localhost` links** open through a port forward. Use the same port number
  when it's free here, otherwise another one.
- **Sign-in links** need their exact callback port. If it's taken here, Graftty
  says so and offers "Open on mini".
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
  the CHROME-4 group), the `graftty-open` skill and `graftty open --help`.
