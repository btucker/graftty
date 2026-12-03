# Remote Macs

Graftty can connect two Macs so you can use one Mac's existing worktrees
and persistent terminal sessions from the other. Both Macs run the Graftty app.
A Linux runner, including one running in Docker, pairs through the same invite flow.

## Pair a host

1. Copy a one-time Tailcat invite in Graftty Settings on the host Mac.
   For a Linux host, run `graftty-runner invite` on the runner.
2. On your Mac, open **Manage Remote Hosts** at the bottom of the sidebar.
   Choose **Add Remote Host…**, paste the invite, and choose **Add**.
   On iPhone or iPad, use **Pair a Host**.
3. In **Add Worktree**, choose the project and its destination host. If the
   host needs a checkout, review the Git origin and the agents to install,
   then choose **Set Up Project**. Once the checkout is ready, select the
   branch and create the worktree.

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

## Trust, revocation, and recovery

Invites identify the host by its public key and contain a single-use secret.
Share the invite privately. Each connection verifies the host's pinned key.
If a saved host reports **Pairing required**, verify its identity on the host
before using a fresh invite. Removing a paired client in the host Mac's
device pairing settings also closes that client's active SSH connection.
