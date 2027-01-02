# Opening a worktree's local pages from another device

Status: approved on 2027-01-01, with all four recommended answers.

## The goal

A worktree runs a page, such as a board on `localhost:3000`. From any Mac, iPhone or iPad, you open it with one action and it behaves as if you sat at the host. It stays usable for as long as it is open. If it can't work, you are told what happened and what to do.

## What happens today

How we know: **seen** means it was tried against a throwaway runner (a headless Linux host). **Read** means it comes from the code and was not tried.

| What you do | What you get today | How we know |
|---|---|---|
| Keep a page open longer than 15 minutes | New requests fail. On iPad, Safari blames the network | Seen, iPad app and Mac client |
| Open a page that calls a second port, such as an API on 3001 | The call fails | Seen, Mac client |
| Open a port from its chip on a Mac | The address changes to `127.0.0.1` and a random port, and changes again after a reconnect | Seen, Mac client |
| Follow a link on that page back to `localhost:3000` | It fails, because that address isn't on this Mac | Seen, Mac client |
| Open a server that listens on all interfaces, on a Mac host | Refused until someone types its address and port into Settings on the host | Read |
| Run `graftty open` on a runner | "operation is unavailable on this host" | Seen |
| Sign in through a page that returns to `localhost`, on a runner | The runner refuses the step that this needs | Seen for that step, not a full sign-in |
| Open a port whose number is already used on this iPhone or iPad | Refused, with an explanation | Read |
| Open the same port from a link and from the port list, on iPhone | Two different browsers that don't share a sign-in | Read |

The small repair (A) fixes the first row for ports that you open from a worktree. Pages from `graftty open` keep the 15 minutes until this design. The other rows are for this design.

## The idea: one access for each worktree page

Today each port is approved by itself. Instead, opening a page creates one access that covers **that device, that worktree and every port the worktree's own programs listen on**, for as long as the page is open.

- It starts when you open any page of the worktree.
- A port that the worktree starts later is included. A program outside the worktree never is.
- The host checks each connection, using the "same server" rule from repair A.
- It ends when you close the page, when you turn off port forwarding for the device, or after a quiet period if a device can't tell that the page closed.

This changes what one tap allows, from one port to all of that worktree's ports. The user should decide that (question 1).

## Three ways to carry the page

### 1. Same port numbers on your device

Your device listens on the worktree's port numbers and passes them to the host.

- Good: every address stays the same, and any browser works, including Safari and your default browser.
- Bad: it fails if your device already uses the number. Two worktrees that both use 3000 can't be open together. On a Mac that also runs development servers, this is common.

### 2. A browser window that belongs to the worktree

Graftty opens the page in a window whose traffic all goes through the host.

- Good: every address stays the same, second ports work, and nothing conflicts with your device or with another worktree. Graftty knows when the page closes and can explain a failure.
- Bad: it isn't your default browser, so your extensions and saved sign-ins aren't there. Today the Mac version needs Google Chrome.
- Unproven: on iPhone and iPad, the system browser view may send `localhost` traffic to the device itself. Graftty already works around this for one port. We need to try it with several.

### 3. A new address for each worktree

Graftty gives the page a name, such as `http://3000.board.localhost:4100/`.

- Good: any browser works, without conflicts.
- Bad: the page sees a different address, which is today's chip problem. Links to `localhost:3001`, sign-in returns and servers that check their address still break, unless Graftty rewrites pages. Rewriting is unreliable.

### Comparison

| | 1. Same ports | 2. Worktree window | 3. New address |
|---|---|---|---|
| Page sees its real address | Yes | Yes | No |
| Second port works | Yes, if the number is free | Yes (to prove on iPhone and iPad) | Only with rewriting |
| Two worktrees on one port number | No | Yes | Yes |
| Your default browser | Yes | No | Yes |
| Knows when the page closes | iPhone and iPad only | Yes | No |
| Can explain a failure in place | Partly | Yes | Yes |

## Recommendation

Use **way 2 as the normal way on every device**, with the one access for each worktree. Keep **way 1 as an explicit choice**, "Open in default browser", for when you need your own browser. Don't build way 3.

Way 2 is the only one where the page keeps its address, second ports work and two worktrees don't collide. Graftty already has part of it. When an agent runs `graftty open` on another Mac, your Mac opens the page in its own Chrome window, through that host. iPhone and iPad have an in-app page view. Today each of these reaches one server per page, so the work is to let it reach all of the worktree's servers.

## What you see

Every entry point opens the same window: a link in the terminal or Chat, the port list, a port chip, or `graftty open`.

Opening:

```
┌ board · via studio-mac ───────────────── ⟳  ⋯ ┐
│ localhost:3000/cards                          │
├───────────────────────────────────────────────┤
│                                               │
│               (the page)                      │
│                                               │
└───────────────────────────────────────────────┘
  ⋯  Open in default browser
     Copy address
     Ports in this worktree:  3000 board · 3001 api
```

The server stopped. The page stays, and it reloads when the server returns:

```
├───────────────────────────────────────────────┤
│ Nothing listens on port 3000 now.             │
│ Waiting for the server to start.  [Close]     │
└───────────────────────────────────────────────┘
```

A different server took the port:

```
├───────────────────────────────────────────────┤
│ A different server now uses port 3000.        │
│ [Open it]   [Close]                           │
└───────────────────────────────────────────────┘
```

| Case | What you see |
|---|---|
| Host disconnects | "studio-mac is disconnected. The page continues when it reconnects." The page stays in place |
| The page calls a port outside the worktree | The call fails. The window says "This page tried to use port 5432, which isn't part of this worktree." |
| An agent runs `graftty open` for a port that isn't part of its worktree | Nothing opens. The command fails with "Port 5432 isn't part of this worktree. Start the server in this worktree, then try again." |
| Server listens on all interfaces | It opens. The host asks once for this worktree, in Graftty on a Mac host. A runner has no screen, so its pairing setting decides |
| Port forwarding is off for this device | "Port forwarding is off for this device. Turn it on in Settings → Devices on studio-mac." |
| "Open in default browser", and the number is in use here | "Port 3000 is already used on this Mac. Open it in the worktree window instead?" |
| Sign-in that returns to `localhost` | It works in the window, because the return address leads to the host |
| Host runs an older Graftty | The page opens the way it does today, and the ⋯ menu says "Update Graftty on studio-mac to use its other ports." |

## Order of work

1. **Try the unproven part:** several `localhost` ports in the iPhone and iPad page view. If it can't work, iPhone and iPad use way 1, which rarely conflicts there.
2. **Host:** one access for each worktree, on Mac hosts and runners. Older apps keep their current behaviour.
3. **Runner gaps:** `graftty open`, and sign-ins that return to `localhost`.
4. **Devices:** send every entry point to the one window, and add the messages above.
5. **Default browser:** add the explicit choice, then remove the random-port chip.

Each step can be released by itself.

## Decisions (the user said yes to all four)

1. **May one tap allow all of a worktree's ports?** Recommended: yes, for that worktree only and while the page is open. Without this, second ports keep failing or need a question each time.
2. **May the Mac chip open a worktree window instead of the default browser?** Recommended: yes, with "Open in default browser" one step away.
3. **Should the Mac window keep its sign-ins between uses?** Recommended: yes, separately for each worktree, and deleted with the worktree.
4. **Is Google Chrome an acceptable requirement on the Mac?** Recommended: yes at first, because it exists already. The alternative is a built-in page view, which is more work.
