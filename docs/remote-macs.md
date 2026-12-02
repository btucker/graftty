# Remote Macs

Graftty can connect two Macs so you can use one Mac's existing worktrees
and persistent terminal sessions from the other. Pairing uses a one-time
invite, and both Macs must be on the same tailnet. This is terminal access,
not screen sharing. Both Macs run the normal Graftty app; no separate server
or system SSH setup is required.

## Pair two Macs

1. On the Mac you want to reach, open **Settings → Devices** and click
   **Copy Invite**.
2. Send the invite to the Mac you work from.
3. On the Mac you work from, open **Settings → Devices** and click
   **Paste Invite…**. You can also click the **Manage Remote Hosts** button
   (the computer icon at the bottom of the sidebar), then
   **Add Remote Mac…**.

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

Click **Connect** beside a saved Mac in **Manage Remote Hosts** to connect on demand. Once connected, its
worktrees and panes appear in the sidebar. Selecting a remote pane opens an
interactive terminal attached to that pane's persistent `zmx` session.
Graftty keeps one client connection per saved Mac and carries terminal,
pane-list, and pane-control traffic through an encrypted WebRTC DataChannel
with mutually authenticated SSH inside it. When several saved routes are
available, Graftty probes them concurrently and uses the first route that
proves possession of the paired host key.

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
not bring **Update Runner…** back.

## Trust, revocation, and recovery

Pairing exchanges public identity keys through a one-time invite. Every
signaling challenge, WebRTC offer, and answer is signed with the keys
established during pairing; captured challenges are short-lived and
single-use.

Every later connection verifies the host's SSH key against the fingerprint
pinned during pairing. If the key does not match, Graftty fails closed and
marks the saved Mac **Pairing required** in the **Remote Hosts** list. Use
**Pair…** there to pair again, with a new invite, only after confirming why
the host identity changed, for example after the other Mac's Graftty
identity data was intentionally reset.

The host can revoke a paired client under **Settings → Devices → Can connect
to this Mac**. Removing it also closes that client's active SSH connection.
The current host accepts one active incoming remote connection at a time;
another client receives a retryable "host busy" failure without displacing
the active connection.

If a connection fails, confirm that both devices are online in the same
tailnet and that Graftty is running on the host.
