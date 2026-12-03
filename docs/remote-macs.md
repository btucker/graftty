# Remote Macs

Graftty can connect two Macs so you can use one Mac's existing worktrees
and persistent terminal sessions from the other. Both Macs run the Graftty app.
A Linux runner, including one running in Docker, pairs through the same invite flow.

## Pair a host

1. Copy a one-time Tailcat invite in **Settings → Devices** on the host Mac.
   For a Linux host, run `graftty-runner invite` on the runner.
2. On your Mac, open **Manage Remote Hosts** at the bottom of the sidebar.
   Choose **Add Remote Host…**, paste the invite, and choose **Add**.
   On iPhone or iPad, use **Pair a Host**. A Mac host shows a six-digit code.
3. On the host Mac, with **Settings → Devices** still open, a request appears
   with your Mac's name and a code. Check that both show the same code, then
   click **Accept**. A Linux runner has no screen and skips this step.
4. In **Add Worktree**, choose the project and its destination host. If the
   host needs a checkout, review the Git origin and the agents to install,
   then choose **Set Up Project**. Once the checkout is ready, select the
   branch and create the worktree.

A Mac accepts new devices only while its **Settings → Devices** pane is open
and in view; the first row of that pane says so. After ten idle minutes it
pauses, and **Make Visible** resumes it. A request waits up to two minutes.
**Accept** turns on a moment after a request appears and is never triggered by
the Return key. If the device you are pairing cancels or disconnects, its
request disappears and a later **Accept** pairs nothing.

## Pair with a Mac nearby

When both devices are on the same network you can skip the invite.

1. On the host Mac, open **Settings → Devices** and keep it open. Its first
   row reads **Visible to nearby devices while this pane is open**.
2. On your Mac, open **Settings → Devices**; on iPhone or iPad, open
   **Pair a Host**. The host appears under **Nearby**.
3. Click **Connect**. A six-digit code appears.
4. Check that the host shows the same code. Click **Accept** on the host and
   **Codes Match** on your device. Nothing is saved until both are clicked.

A Mac can be found only while its **Settings → Devices** pane is open and in
view, the screen is unlocked, and the pane was used in the last ten minutes.
At any other time it advertises nothing and listens for nothing. Hosts you
have already saved are listed as **Already added**. After three nearby
requests end without **Accept**, the Mac turns nearby pairing off until
**Make Visible** is clicked. A declined device is ignored until the pane is
next opened. If macOS or iOS has refused Graftty the local network, the pane
says so and links to the setting. Pairing by invite still works from any
network.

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

Invites identify the host by its public key and contain a single-use secret
that expires after an hour. Share the invite privately. A Mac host trusts a
device only after someone clicks **Accept**. The code on both screens comes
from both devices' keys, the invite and a random value the device sends
encrypted, so a request made with a copied invite shows a different code.
Declining spends the invite.

Nearby pairing uses the same **Accept**. A visible Mac advertises a Bonjour
service, `_graftty-pair._tcp`, with its name, device ID, kind and key
fingerprint, and nothing else. Nothing a nearby device can reach before
**Accept** touches terminals, files or the trusted-device list. Both sides
commit to a random value before either reveals it, so someone relaying
between the devices cannot steer both screens to the same code. The device
also asks you to confirm the code, because any machine on the network could
advertise a familiar name and accept by itself. On **Accept**, the Mac sends
that device, encrypted, an invite only its key and ID can redeem, valid for two
minutes.

Each connection verifies the host's pinned key. If a saved host reports
**Pairing required**, verify its identity on the host before using a fresh
invite. Removing a paired client in **Settings → Devices** on the host also
closes that client's active SSH connection.
