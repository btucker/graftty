<p align="center">
  <img src="Resources/AppIcon.png" alt="Graftty app icon" width="128" />
</p>

# Graftty

A worktree-native terminal for running many coding agents at once, built on [libghostty](https://ghostty.org) and [zmx](https://zmx.sh/).

Graftty organizes persistent terminal sessions by Git worktree. Every project and worktree gets its own split layout of terminals, and those terminals keep running when you switch away, quit the app, or pick the work up from your phone. Graftty also tracks what each agent is doing, so the sidebar shows which ones need you.

<p align="center">
  <img src="docs/hero.png" alt="The Graftty window: a project rail and a sidebar of pinned agents and recent worktrees with agent recaps, beside a Claude Code session" width="960" />
</p>

## Core features

### Worktrees first

- **One sidebar for every project.** A project rail on the left; each project's worktrees are grouped into **Needs you**, **Pinned Agents**, **Working**, and **Recent**.
- **Terminals that survive.** Every pane is backed by a [zmx](https://zmx.sh/) session, so shells, servers, and agents keep running across worktree switches and app restarts.
- **Splits per worktree.** Each worktree remembers its own split layout. Graftty uses libghostty for the terminal itself, so rendering, fonts, and input behave like Ghostty.
- **Git status at a glance.** Rows show the linked PR or MR (`#123` for GitHub, `!123` for GitLab) and its CI status, plus how far the branch is ahead of or behind the default branch. Ports your panes listen on appear as chips in the header.
- **Create and clean up worktrees** from the sidebar, the CLI, or your phone. When a worktree's PR or MR merges, its row offers a remove button.

### Built for coding agents

- **Claude Code and Codex plugins.** Graftty installs provider plugins that connect agents to the app through hooks and skills. It offers to install them on first launch, and they also live under **Settings → Agents**.
- **Attention that means something.** When an agent asks a question or sends a notification, its worktree moves to **Needs you** with a badge and an optional desktop notification. Finished agents stay where they are with an unread result, and busy agents show as working.
- **Worktree briefs.** Agents keep a short recap of each worktree: what it's for, what's done, decisions made, and what's next. You see it in the sidebar and in the **Context** panel, so you can switch back into a worktree without rereading the transcript.
- **Pinned agents with roles.** Pin long-lived agents (a lead, a release manager, a crash investigator) and give each durable instructions in a `GRAFTTY.md` file.
- **Agent teams.** Agents in one repository can see each other, message each other's inboxes, and react to PR and CI events. One agent can start another in a new worktree with `graftty worktree add <name> --agent claude`.
- **Native previews.** An agent can run `graftty preview explanation.html chart.png` to show HTML, images, and documents in a native Quick Look window without taking focus from the terminal. On your phone, new previews open automatically for the focused pane you control.

<p align="center">
  <img src="docs/screenshots/file-previews/mac-preview.png" alt="A native Quick Look preview tray showing an HTML explanation opened with graftty preview" width="720" />
</p>

### Take it anywhere

<img align="right" src="docs/screenshots/mobile-terminal.png" alt="Graftty on iPhone attached to a running Codex session on a paired MacBook Pro" width="300" />

- **iPhone and iPad.** GrafttyMobile pairs with your Mac and attaches to the same live sessions. You can type, take control of a pane's size, answer agents, create worktrees, and view previews. On iPad, panes split side by side.
- **Remote hosts.** Pair another Mac or a running Linux container with its Graftty invite. In **Add Worktree**, choose the host. If it needs the project, Graftty can clone it and install the agents you choose. The Mac app also supports installing a runner on Linux over SSH. See [Remote Macs](docs/remote-macs.md) and [Remote runners](docs/remote-runner.md).
- **Web access.** Use private HTTPS on your Tailscale addresses or [preauthorize one temporary browser](#temporary-web-access) before leaving your Mac.
- **Windows.** Run the Linux runner container on Windows 11 with Docker Desktop or WSLC; see [Run the runner in Docker](docs/remote-runner.md#run-the-runner-in-docker).

<br clear="right" />

### Scriptable

The bundled `graftty` CLI lets anything running in a pane drive the app:

```sh
graftty notify "tests passing"                 # badge this worktree in the sidebar
graftty pane add --command "pnpm dev"          # split and run a command
graftty worktree add fix-auth --agent codex    # new worktree with an agent in it
graftty pane show fix-auth:1 --lines 200       # read another worktree's pane
graftty team send fix-auth "rebase on main"    # message a teammate agent
graftty preview report.html                    # open a native preview
```

See the [CLI reference](docs/cli.md) for more commands and examples.

## Installing

```sh
brew tap btucker/graftty
brew install --cask graftty
```

Installs `Graftty.app` to `/Applications` and symlinks the `graftty` CLI onto `PATH`. On first launch, macOS will block the app with Gatekeeper — approve it under System Settings → Privacy & Security (on Sonoma, right-click → Open). Uninstall with `brew uninstall --cask --zap graftty`.

Graftty updates itself. On first launch, you'll be asked whether
Graftty may check for updates automatically — if you agree, a small
indicator appears in the window titlebar when a new version is
available, and clicking it installs the update. You can also trigger a
check manually from `Graftty → Check for Updates…`.

## Building

Requires Xcode 26 or later to build. Graftty supports macOS 14 Sonoma or later.

```sh
scripts/deps prepare   # builds libghostty and zmx from deps/ (first run downloads Zig)
swift build
```

Open `Package.swift` in Xcode to run the app. For GrafttyMobile, run
`scripts/deps prepare --platforms macos,ios` first.

libghostty and zmx are built from pinned upstream commits plus the patch
series in this repository; see [deps/README.md](deps/README.md).

## Temporary Web Access

**A Web session grants terminal control.** Use a trusted browser in a private
window. Keep the one-time code separate from the URL. Use a private password
manager if you need the code later. Never paste it into a shell or a message.

In **Settings → Advanced → Web Access**, enable private Web Access. It still
requires the same Tailscale owner. Browsers on the host Mac also require a
code from **Browser on this Mac** because a local proxy can look like you.
Never forward the private Web Access port, including through another device
signed into your Tailscale account.

To use a browser without Tailscale, prepare access while at your Mac.

1. Reserve a dedicated HTTPS origin on this Mac's MagicDNS name. Use a
   [Funnel TCP port](https://tailscale.com/docs/reference/tailscale-cli/funnel#use-a-tcp-forwarder)
   (443, 8443 or 10000) distinct from private Web Access. Check existing
   Serve and Funnel routes first. Never share the origin with another app
   or reuse an origin that could have a service worker.
2. Choose that port under **Temporary Web Access via Funnel**. Click
   **Prepare temporary access**. Save the temporary Base URL and the code
   separately. Anyone with both can redeem the code first. If the code
   becomes used unexpectedly, revoke access immediately.
3. If Funnel is authorized on your network, run the foreground command shown
   by Graftty in a separate Terminal window. For example, with public port
   8443 and a sample local port of 51234, use
   `tailscale funnel --tcp=8443 tcp://127.0.0.1:51234`. Use the actual
   loopback port shown. Raw TCP passes TLS through to Graftty. Leave the
   command running and your Mac awake. Avoid background mode, HTTP proxies
   and TLS termination. Graftty never changes Tailscale settings.
4. Visit the exact temporary HTTPS URL, verify the hostname and certificate,
   and enter the code. Both the unused code and the resulting session end
   **eight hours after issue**. A reload in the same tab resumes access if
   tab storage is available. Closing the tab may lose access. A new code
   requires the Mac. GrafttyMobile pairing grants no browser approval.
5. While a web client is connected, the Mac breadcrumb shows **Web connected**.
   Use its menu or Settings to revoke temporary access. Revocation closes
   sockets immediately. It cannot undo commands or erase data already seen.
   Close the private window when finished.

**Stop forwarding before releasing the port**, changing Web Access or
quitting Graftty. Press Control-C in the foreground Terminal, then verify
with `tailscale funnel status`. If the example route remains, use
`tailscale funnel --tcp=8443 off` with your chosen port and verify again.
Avoid resetting unrelated routes. Release the loopback port in Settings.
Expiry and revocation keep the port reserved until release. A restart clears
approval and frees the port. A stale route could forward to a different
process that later uses it.

## Developing the web client

Graftty's browser-facing web access client lives in `web-client/` (React +
Vite + TypeScript + TanStack Router). If you change anything under
`web-client/`, rebuild the bundle that ships with the app:

```bash
./scripts/build-web.sh
```

This refreshes `Sources/GrafttyKit/Web/Resources/{index.html,app.js,app.css}`.
CI verifies the committed bundle matches a fresh build.

You need `node` (LTS) and `pnpm` installed locally for web-client work:

```bash
brew install node pnpm
```

If you only touch Swift, you need neither — the committed bundle is what
`swift build` ships, and Homebrew users get the prebuilt tarball.

## Further reading

- [Agents in Graftty](docs/agents.md): pinned agents, `GRAFTTY.md` instruction files, and agent teams.
- [The graftty CLI](docs/cli.md): common commands, with examples.
- [Remote Macs](docs/remote-macs.md): pairing, reconnection, and the trust model.
- [Remote runners](docs/remote-runner.md): Linux hosts, Docker containers, and Windows (WSLC).
- [`SPECS.md`](SPECS.md): the authoritative EARS-style behavior spec.
- [`docs/`](docs): design notes and architecture details.

## License

MIT — see [`LICENSE`](LICENSE).
