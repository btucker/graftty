# Mac Settings redesign

Date: 2026-12-02. Scope: the macOS app's Settings window only. GrafttyMobile is unchanged.

## Intent

Pairing two Macs is hard to find. The Mac you want to reach copies its invite under
**Settings → Web Access → Device Pairing**, a tab named after an unrelated Tailscale web
server. The Mac you work from pastes that invite in a different place entirely: the
sidebar's **Manage Remote Hosts → Add Remote Mac…**. Since #919 made Tailcat invites the
only way to pair, this is the main remote-access path and it deserves a correctly named
home where both halves sit together.

The user's stated complaint is the "Web Access" label on Mac pairing. The rest of the
regrouping below is the designer's proposal, accepted as part of option B.

## Goals

- One pane, **Devices**, answers "where do I click to pair two Macs?" for both Macs.
- Every existing control keeps working and appears exactly once in Settings.
- Leave a natural place for nearby-host discovery, which is designed separately afterwards.

## Non-goals

- Nearby discovery itself. Nothing for it ships in this change, not even a placeholder row.
- New preferences (appearance, terminal, notifications).
- Any change to GrafttyMobile, the pairing protocol, or the invite format.
- Changing preference keys or stored values. No migration is needed.

## Anti-goals

- Day-to-day connecting must not require Settings. The sidebar's Manage Remote Hosts
  button and its popover (Connect, Retry, live status, Update Runner…, Add Remote Mac…,
  Add Remote Runner…) stay exactly as they are.
- No control may disappear or change behavior as a side effect of moving.

## Approaches considered

- **A. Rename only.** Pairing gets its own "Devices" tab; nothing else moves; pasting stays
  in the sidebar. Cheapest, but pairing two Macs still spans two places.
- **B. One Devices tab for both directions.** Copy and paste invite side by side, with both
  device lists underneath. Moderate work. **Chosen by the user**: it is the only option
  that puts both halves of pairing in one pane.
- **C. Sidebar-style Settings** with about ten panes, split into Sharing and Hosts. Most
  room to grow, but thin for about twenty controls, pairing is still split across two
  panes, and it is the most work.

## Design

The Settings scene keeps the standard `TabView` with four tabs, in this order.

### General (`gear`)

A grouped form with section headers. Controls and copy are unchanged; only the grouping is new.

| Section | Controls |
|---|---|
| Worktrees | Automatically sleep idle system zsh worktrees; Sleep after N minutes; existing caption |
| Sidebar | Show project rail; existing caption |
| Editor | Editor radio group, Application picker, CLI command; existing caption |
| Updates | Receive pre-release updates; existing caption |

### Devices (`laptopcomputer.and.iphone`)

Three sections.

**Pair**

- "Let a device connect to this Mac" with a **Copy Invite** button. Same behavior as
  today's Copy Tailcat Invite, including the copied state, the "still starting" message
  and the startup-failure message. None of this has a spec today; add them.
- "Connect this Mac to another host" with a **Paste Invite…** button. It presents the
  existing `AddRemoteMacSheet` on the Settings window.

**Can connect to this Mac**

- Today's paired-devices list: name, kind, fingerprint, paired date, the Port forwarding
  picker, Remove. Behavior unchanged, including live-session revocation on Remove.
- "No paired devices yet." when empty.
- **Keep Mac awake while Graftty is running**, moved from General with its caption and
  error text, as the last row of this section.

**This Mac connects to**

- One row per saved remote host (`RemoteMacsModel.savedRemoteMacs`): name, kind (Mac or
  Linux runner), and the same status dot and text the sidebar popover shows. Status is
  read-only here: no Connect or Retry button.
- **Update Runner…** on rows where the popover would offer it, which today means only
  while that runner is connected; it presents the existing maintenance sheet. An offline
  runner is connected from the sidebar first.
- **Remove** on every row. This is new: the Mac has no way to remove a saved host today,
  although the invite error "Remove its old pairing explicitly" already assumes one.
  It follows what GrafttyMobile's `RemoteConnectionCoordinator.forget` does, with the
  details below. The row, its worktrees in the sidebar, and its entry in the popover
  disappear without a restart.
- A final row with **Add Remote Runner…**, presenting the existing Linux setup sheet.
- "No remote hosts added yet." when empty.

#### Removing a saved host

Removal is local only. It does not contact the other host and adds no protocol.

- **Order.** Confirm, then: disconnect; remove the trust pin (a missing pin is fine);
  clear the saved Tailcat endpoint from Keychain (`TailcatCredentials.saveEndpoint(nil,
  for:)`, best effort); clear the cached snapshot; delete the saved record last. If
  removing the pin or deleting the record fails, the row stays and shows the error, so
  the user can retry and no pin is left behind without a row to remove it from.
- **Shared pins.** Pins are keyed by device ID; saved records by device ID plus
  fingerprint. If another saved record has the same device ID, keep the pin.
- **Open windows.** Removal is allowed while that host's terminals are open. Any main
  window showing the host returns to local content, and its remembered remote selection
  is cleared rather than left pointing at a host that no longer exists.
- **Confirmation for a Mac.** Says that host's terminals close on this Mac, and that the
  other Mac still trusts this Mac until this Mac is removed from its Devices list.
- **Confirmation for a Linux runner.** Says that host's terminals close on this Mac, that
  the runner keeps this Mac's key (the runner has no unpair command), and that the saved
  setup details behind Update Runner… are forgotten: adding the runner again by invite
  does not bring Update Runner… back.

### Agents (`person.2.fill`)

Today's Agent Teams pane, renamed. Sections: New agents, Provider plugins, then **Team
events** holding the routing matrix and the per-event prompt. Controls and copy unchanged.

### Advanced (`gearshape.2`)

- **Web Access**: today's section unchanged (enable, port, status, Base URL, footer).
- **Maintenance**: Restart ZMX… with its caption and confirmation.

### Wording

- Buttons say "Invite", not "Tailcat Invite". Captions may mention that an invite works
  from any network.
- `AddRemoteMacSheet`'s help text changes to point at **Settings → Devices** on the other Mac.
- Mobile's Add Host caption that says "from Graftty Settings on a Mac" stays true and is
  left alone.

## Calls made by the designer

These were not decided by the user; change them freely if they prove wrong.

- General's section names, the Agents rename, and moving Web Access and Restart ZMX to Advanced.
- Keep Mac awake lives in Devices, because its caption describes remote availability.
- Sheets opened from Settings attach to the Settings window, not the main window.
- Everything under "Removing a saved host": local-only removal, the step order, keeping
  a shared pin, allowing removal with terminals open, and letting runners be removed
  even though Update Runner… is lost.
- Devices lists saved hosts, not raw trust pins. A pin with no saved record is not shown.
- The paired-devices list also refreshes when the Settings window becomes key, so a
  device that just redeemed an invite shows up without reopening the tab.
- Tab icons as listed.

## Constraints

- `SPECS.md` is generated. Update the `@spec` texts that name a tab (at least ZMX-8.1,
  TEAM-1.6, TEAM-1.8, AGENT-6.46, AGENT-6.173, AGENT-6.178, IOS-2.4; grep for others), add
  new specs for the Devices pane and for removing a saved host, and regenerate.
- No literal quotes in `@spec` titles.
- Follow RED/GREEN: the host-removal behavior and any extracted pane logic get failing
  tests first. Existing tests that build these panes must keep passing.
- Update docs that name the old tabs: `docs/remote-macs.md` (also stale about Bonjour
  pairing; rewrite its pairing section for invites), `docs/agents.md`,
  `docs/remote-runner.md`. `CLAUDE.md`'s "Settings → General → Receive pre-release
  updates" stays correct.

## Known extra work

The Settings scene has no sheet plumbing today. The Add Remote Mac sheet state, the Linux
setup preparation and completion, and the maintenance sheet wiring are private to
`MainWindow`, and the Linux sheet needs `appState.repos`. All of it is reachable from the
app (`services.remoteMacsModel`), so this is an extraction to share between the main
window and Settings, not a blocker.

## Left to the builder

- File layout and how panes are split into views.
- How host removal is exposed on `RemoteMacsModel` and how it is made testable.
- Exact captions, spacing and minimum window size per tab.
- Spec ID numbering within the existing prefixes.
