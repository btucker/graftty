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

### Linux development

To run a prebuilt host, follow [Remote runners](docs/remote-runner.md).
The compiler checks below apply only to building and testing Graftty from source.

From a checkout on x86_64 or aarch64 Linux, run `scripts/linux/preflight.sh`
with Bash. It works before Swift is installed, makes no downloads and exits
nonzero if a prerequisite is missing. It checks local tools, not network
access or whether the whole package compiles.

- Use the Swift toolchain with SwiftPM from the [CI image](scripts/linux/SWIFT_IMAGE)
  as a version reference. The source uses `@concurrent`, which requires at
  least Swift 6.2 even though the manifest declares an earlier tools version.
- Provide Clang for Tailcat or set `CC` to an available C compiler. Install
  zlib development headers (`zlib1g-dev` on Ubuntu) and `flock` (util-linux).
- Run `scripts/swiftpm test --filter LinuxProcessStatTests` for a first test.
  The wrapper waits for the shared build lock and prepares patched SSH and
  Tailcat dependencies. A cold build downloads pinned Go and package sources
  and can compile the full test target even with a filter. Zig is used for
  packaging zmx and is unnecessary for this check.

With Python 3.11 or later, these checks run without Swift or a build lock.

```sh
python3 -B scripts/linux/test-preflight.py
python3 -B scripts/check-linux-test-allowlist.py
python3 -B scripts/generate-specs.py --check
```

### Apple development

Requires Xcode 26 or later to build. Graftty supports macOS 14 Sonoma or later.

```sh
scripts/deps prepare   # builds libghostty and zmx from deps/ (first run downloads Zig)
swift build
```

Open `Package.swift` in Xcode to run the app. For GrafttyMobile, run
`scripts/deps prepare --platforms macos,ios` first.

libghostty and zmx are built from pinned upstream commits plus the patch
series in this repository; see [deps/README.md](deps/README.md).

## Web Access

**Pairing grants terminal control.** Use a browser profile you control. Keep
the address and port dedicated to Graftty. Never forward them or reuse an
origin that another app or service worker controls. Stop any public forwards
you set up in an earlier release before changing Web Access.

1. Open **Settings → Advanced → Web Access**. Enable access and check each
   address you want to serve. Tailscale requires the same owner account on
   both devices. Local addresses work without Tailscale.
2. For LAN only, choose **Certificate…** and transfer the public certificate
   directly from this Mac to your device over a trusted channel. Install and
   trust it before opening the link. On iPhone or iPad, install the profile,
   then enable trust in **Settings → General → About → Certificate Trust
   Settings**. Never bypass a certificate warning. Each address has its own
   certificate. After a year, refresh the address list and install the new
   certificate. Remove old certificates when you stop using them.
3. Choose **Pair Browser**. Scan the QR code or copy the private link into
   your browser within two minutes. Keep Web Access visible. On the same
   Mac, put Settings and the browser side by side. Accept only if you
   started the request and the numbers match.
4. Bookmark the ordinary URL. The same browser profile can reconnect with
   its saved key. Changing the address or port, clearing site data or leaving
   a private window may require pairing again.
5. **Web connected** appears while a browser is connected. Choose **Revoke**
   there or under Web Access to disconnect that browser and remove its
   approval. Turning off Web Access stops sessions but retains approvals.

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
