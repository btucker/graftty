# Remote Macs

Graftty can connect two Macs so you can use one Mac's existing worktrees
and persistent terminal sessions from the other. Pairing uses a one-time
invite and works from any network: both Macs need only outbound internet
access. Connections use Tailcat, an encrypted transport that needs no open
inbound port. This is terminal access, not screen sharing. Both Macs run
the normal Graftty app; no separate server or system SSH setup is required.

## Pair two Macs

1. On the Mac you want to reach, open **Settings → Devices** and click
   **Copy Invite**.
2. Send the invite to the Mac you work from.
3. On the Mac you work from, open **Settings → Devices** and click
   **Paste Invite…**. You can also click the **Manage Remote Hosts** button
   (the computer icon at the bottom of the sidebar), then
   **Add Remote Mac…**. It shows a six-digit code and waits.
4. Back on the Mac you want to reach, with **Settings → Devices** still open,
   a request appears with the other Mac's name and a code. Check that both
   Macs show the same code, then click **Accept**.

A Mac only accepts a new device while its **Settings → Devices** pane is open
and in view; the first row of that pane says so. If nobody has used the pane
for ten minutes it pauses, and **Make Visible** starts it again. A request waits up
to two minutes. Someone has to be at the Mac you want to reach to accept, so
an unattended Mac cannot be paired. **Accept** turns on a moment after a
request appears and is never triggered by the Return key. If you cancel on
the device you are pairing, or it disconnects, its request disappears and a
later **Accept** pairs nothing.

## Pair with a Mac nearby

When both devices are on the same network you can skip the invite.

1. On the Mac you want to reach, open **Settings → Devices** and keep it
   open. Its first row reads **Visible to nearby devices while this pane is
   open**.
2. On the Mac you work from, open **Settings → Devices**. On an iPhone or
   iPad, open **Pair a Host**. The other Mac appears under **Nearby**.
3. Click **Connect**. A six-digit code appears.
4. On the Mac you want to reach, check that the request shows the same code,
   then click **Accept**. The device connects.

A Mac can be found only while its **Settings → Devices** pane is open and in
view, the screen is unlocked, and the pane was used in the last ten minutes.
At any other time it advertises nothing and listens for nothing. A Mac that
is looking for others is visible itself, for the same reason. Hosts you have
already saved are listed as **Already added**.

If three nearby requests end without **Accept**, the Mac turns
nearby pairing off and says so in the first row; **Make Visible** turns it
back on. A device you decline is ignored until the pane is next opened. If
macOS or iOS has refused Graftty the local network, the pane says so and
links to the setting. Pairing by invite is not affected by any of this and
still works from any network.

The client saves the paired Mac by its stable device ID and full public key,
not by one changeable hostname or IP address. Paired Macs appear under
**This Mac connects to** in **Settings → Devices** and in the sidebar's
**Remote Hosts** list.

**Settings → Devices** has two lists. **Can connect to this Mac** shows the
devices paired to this Mac, with their port-forwarding permission and a
**Remove** button, plus the **Keep Mac awake while Graftty is running**
toggle. **This Mac connects to** shows the saved hosts with a read-only
connection status, **Update Runner…** for Linux runners with saved setup
details, **Remove**, and **Add Remote Runner…**. To connect, retry, or pair
again, use the sidebar's **Manage Remote Hosts** list.

Click **Connect** beside a saved Mac in **Manage Remote Hosts** to connect
on demand. Once connected, its worktrees and panes appear in the sidebar.
Selecting a remote pane opens an interactive terminal attached to that
pane's persistent `zmx` session. Graftty keeps one client connection per
saved Mac and carries terminal, pane-list, and pane-control traffic through
Tailcat, with mutually authenticated SSH inside it.

To request a reconnect from any directory, run:

```sh
graftty remote reconnect "Studio Mac"
```

Use the exact saved name from the **Remote Hosts** list or a device ID.
Graftty must be running locally. The command confirms that the request was
accepted; check the **Remote Hosts** list for connection status. If a name matches multiple
Macs, the error lists their device IDs. Macs that need pairing must be paired
again in the app.

From a shell on the host Mac, ask a connected viewing Mac to reconnect:

```sh
graftty remote reconnect-client "Laptop"
```

Use the viewing Mac's paired name or device ID. A targeting error lists
connected clients. Both Macs need this command's support, and the control
channel must still work. If the connection is completely broken, run
`graftty remote reconnect` on the viewing Mac instead. Neither command resends
team messages.

## Remove a host

Under **This Mac connects to** in **Settings → Devices**, click **Remove**
beside a saved host and confirm. Its terminals close on this Mac. Removing a
Mac does not remove this Mac from that Mac's trust list: it still trusts this
Mac until you remove this Mac under **Settings → Devices** there. For a Linux
runner, the runner keeps this Mac's key, and the saved setup details behind
**Update Runner…** are forgotten; adding the runner again with an invite does
not bring **Update Runner…** back. If the removed host is also reachable
through another connected Mac, its worktrees can still appear through that
Mac.

## Trust, revocation, and recovery

Pairing exchanges public identity keys through a one-time invite. The invite
carries the host's public identity and a one-time secret that expires after
an hour. The host keeps only a hash of the secret, accepts it once, and holds
it in memory, so quitting Graftty on the host cancels any outstanding invite.
A Mac host does not trust a device just because it holds an invite: it shows
a request on its **Settings → Devices** pane and trusts the device only when
someone clicks **Accept**. The six-digit code on both screens is derived from
both devices' keys, the invite and a random value the device sends encrypted,
so a request raised by someone else with a copied invite shows a different
code. Declining a request spends the invite, so copy a new one afterwards. A
request that times out, or arrives while the pane is closed, leaves the
invite usable until it expires. A Linux runner has no screen, so it still
trusts the device that redeems its invite. The client pins the host's key
from the invite.

Nearby pairing uses the same **Accept**. While visible, a Mac advertises a
Bonjour service, `_graftty-pair._tcp`, carrying its name, device ID, device
kind, and the fingerprint of its public key, and nothing else. A device that
asks to pair sends its name and public keys; nothing it can reach before
**Accept** touches terminals, files or the list of trusted devices. Both
sides commit to a random value before either reveals it, and the code covers
every byte both sent, so someone relaying between the two devices cannot
steer both screens to the same code, and each attempt is one that reaches
the Mac's screen. That is why three unaccepted requests turn nearby pairing
off. On **Accept**, the Mac issues an invite that only the accepted device's
key and ID can redeem, valid for two minutes, and sends it encrypted to that
device. That is the only time the Mac's Tailcat address crosses the local
network.

Every later connection verifies the host's SSH key against the fingerprint
pinned during pairing. If the key does not match, Graftty fails closed and
marks the saved Mac **Pairing required** in the **Remote Hosts** list. Use
**Pair…** there to pair again, with a new invite, only after confirming why
the host identity changed, for example after the other Mac's Graftty
identity data was intentionally reset.

The host can revoke a paired client under **Settings → Devices → Can connect
to this Mac**. Removing it also closes that client's active SSH connection.
Several paired devices can be connected to the host at the same time. A new
connection from a device that is already connected replaces that device's
earlier connection.

If a connection fails, confirm that both Macs have outbound internet access
and that Graftty is running on the host. If pairing reports that the host did
not accept, open **Settings → Devices** on the host and try again. Both
devices need a version of Graftty that asks for acceptance; the host turns an
older client away at once, and that client reports that the host refused the
invite.
