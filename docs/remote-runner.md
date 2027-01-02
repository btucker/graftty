# Remote runners

A remote runner is Graftty's headless host on Linux. Install it from your Mac
over SSH, or run it as a container; see [Run the runner in Docker](#run-the-runner-in-docker).

Use Graftty on your Mac to install a headless Swift host on Linux,
import committed projects, and open persistent remote terminals.

## Prepare the host

1. Use a Linux host with an x86_64 or ARM64 CPU and systemd. Archives are built and tested on Ubuntu 24.04. Other distributions and releases are untested, but setup allows them when the required capabilities and binaries work.
2. Install Git, curl, Bash, Python 3, GNU coreutils, and flock on the host.
3. Verify that your Linux account has a working systemd user session:

   ```sh
   systemctl --user show-environment
   ```

4. From Terminal on your Mac, connect with `ssh user@host` or your SSH config
   alias. Complete authentication and verify the server's SSH host key.
5. Verify that the same destination works without an interactive prompt:

   ```sh
   ssh -o BatchMode=yes -o StrictHostKeyChecking=yes user@host true
   ```

6. Make sure the host has outbound internet access. Graftty reaches the runner
   over Tailcat, an encrypted connection that needs no open inbound port. Setup
   binds the runner's own listeners to loopback, so nothing new is exposed. A
   release that predates Tailcat is instead installed listening on all
   interfaces, and your Mac needs a direct route to its port 8801.

Setup checks and enables lingering for your account so the user service keeps
running after SSH disconnects. It does not request interactive authorization.
If the host denies this change, setup stops before installing and asks the host
administrator to run `sudo loginctl enable-linger USER`, then retry.

## Install and connect

1. In Graftty's **Remote Hosts** menu, choose **Add Remote Host…** and then **Install on Linux via SSH…**.
2. Enter the SSH destination and Linux project root.
3. Leave **Release version** blank to install the latest published release, or
   enter a release that includes Linux archives. A release build of Graftty
   prefills its own version. For a local build, choose
   **Choose Development Archive…** and select the archive for the host's CPU.
4. Review **Install Codex if missing**, **Install Claude Code if missing** and **Install Antigravity if missing**. All are selected by default. Existing installations are preserved.
5. Select the local repositories to import and choose a branch for each.
6. Choose **Set Up and Connect**.

The setup flow verifies release archive checksums and checks that the host, CLI, and terminal binaries can execute before modifying an existing installation. Incompatible runtime libraries or architectures produce an error. It then installs a service for your Linux
account, and exchanges public identity keys through your existing SSH connection.
The host then appears among your saved remote connections, reached over Tailcat.

Only committed branch and tag history is imported, including unpushed commits.
Working edits, untracked files, ignored files, stashes, and local Git configuration
are excluded. Set up repository credentials on Linux separately if you need to
fetch or push using the restored origin.

## Install with one command on the host

Instead of setting up from the Mac, you can sign in to the Linux host as the
user who will own the runner and run:

```sh
curl -fsSL https://raw.githubusercontent.com/btucker/graftty/main/scripts/linux/install-runner.sh | bash
```

The script installs the latest published release for the host's CPU after
verifying its checksum, enables lingering, and starts the runner as a systemd
user service bound to loopback. It then prints a one-time invite; add it as
described in [Add a runner with an invite](#add-a-runner-with-an-invite).
Options go after `bash -s --`: `--version 1.2.3` installs a specific release,
and `--no-invite` skips the invite for unattended setup. Run
`~/.local/bin/graftty-runner invite` later to get one. It does not import projects or install agent CLIs; create worktrees on
the runner from the Mac or run `claude` and `codex` installers yourself.

## Set up from the Mac CLI

Keep Graftty running on the Mac, then run:

```sh
graftty remote setup-linux user@host --version 1.2.3 --project ~/projects/app
```

Use a published version with a Linux archive. For a local build, replace
`--version 1.2.3` with `--archive /path/to/graftty-linux.tar.gz`.
Repeat `--project PATH` to import multiple repositories, or omit it to install
only the host. Each project checks out its current local branch; `--branch NAME`
selects the same branch in every chosen repository. `--project-root '~/projects'`
sets the Linux destination directory. Quote `"~/projects"` to preserve the Linux
home-relative path rather than expanding it in the Mac shell.

Progress is written to stderr. Add `--json` for a machine-readable final result.
The command installs the host and missing agent CLIs, imports committed history,
saves the pairing in the Mac app, and requests a connection. A successful return
acknowledges that request; check the app sidebar for connection status. Ctrl-C
cancels setup; completed installation and repository imports remain for retry.

The Linux archive includes the same `graftty` CLI for pane control, worktree
creation/removal, team messaging, hooks, and Attention reports, plus
`graftty-runner` for service administration. Mac GUI operations, enrollment from
Linux, and managing onward host connections are not supported by the headless
runtime.

## Add a runner with an invite

A runner that is already running, such as a container or a service you
installed by hand, prints a one-time invite on request:

```sh
graftty-runner invite
```

On the Mac, with Graftty running, pass that line to:

```sh
graftty remote add 'graftty-invite-1:…'
```

The invite carries the runner's identity, its Tailcat address and a secret that
works once and expires after an hour. Treat it like a password: anyone who sees
it before you use it can add their own Mac. Restarting the runner cancels
unused invites. In the Mac app, **Remote Hosts → Add Remote Host…** accepts the same
invite. On mobile, paste it in **Pair a Host**.

## Create a worktree on a paired host

1. Open **Add Worktree** for the project and choose the runner in **Host**.
2. If the host needs the project, choose how to set it up.
   - **Copy from This Mac** is available when Graftty knows the source checkout's
     Git origin. It sends committed local branches and tags over the paired
     connection, including unpushed commits. The runner checks out the
     source's current branch and saves the reviewed origin for future fetches.
     Working edits, stashes, and Git credentials stay on the Mac. On mobile,
     choose a directly paired source checkout to copy through the device.
   - **Clone from origin** downloads the repository using the runner's Git
     credentials. Answer Git or SSH prompts in the setup terminal. GitLab
     may ask for your username and a token. Password input is hidden by Git.
   Select any missing agents to install and choose **Set Up Project**. Update
   both ends of the pairing to use history transfer and interactive sign-in.
3. Choose the branch and agent, or **Shell only**, and create the worktree.

Add Worktree uses the runner's saved settings by default. To refresh Codex skills
and plugins before creating a worktree, expand **Worktree options** and select
**Copy Codex skills and plugins** on Mac or choose a **Configuration source**
on mobile. Copying also updates the Git author for the checkout and its linked
worktrees. Codex permission defaults come from the runner's own `~/.codex/config.toml`.

When you select **Claude** on a Linux runner, you can also use the source checkout's
personal Claude preferences, `CLAUDE.md`, and user skills. On a previously
configured runner, select the configuration source in **Add Worktree**. Graftty
pins that revision to the new worktree. Its panes use the runner's own Claude
installation, login, and session storage. The same checkout on another paired
client can select a different revision. Graftty keeps the personal files outside
Git in the runner's state directory. An ordinary `docker exec` shell uses the
runner's global settings. Use a Graftty pane to run Claude with the worktree's
configuration.

When a source checkout is available, setup copies its configured Git author name
and email to the destination repository. Linked worktrees inherit that
identity. A source field with no configured value leaves the destination value in place.

Choose a configuration source to install its user skills and plugins for Claude,
Codex, or Antigravity. OpenSSH runner setup and **Update Runner…** can also copy configuration for each
selected tool. Setup copies skills from each provider's native user directories.
Antigravity skills referenced only through a personal discovery manifest are outside
this copy. By default, Graftty keeps any differing destination skill in place and reports the collision; enable **Overwrite changed skills** (or choose **Overwrite Changed Skills** in the skipped-skills notice) to replace changed destination skills with the local version while preserving unrelated skills.
Plugins that are disabled on the source stay disabled on the destination. The host uses each provider’s CLI and verifies its installed
inventory. For directory-only plugins, Graftty copies the plugin package into a
private directory. Setup lists plugins it could not install. Existing plugins on
the destination stay installed. Each provider uses its own login on the destination.

The portable Claude preferences are model, effort level, language, thinking mode,
verbose output, turn duration, and spinner tips. The runner installs the bundled
Graftty plugin separately. Nested Dev Container placements use their separately
provisioned profiles.

The Docker image includes `rsvg-convert` for worktree drawings. On a standalone
Ubuntu runner, install `librsvg2-bin` to see those drawings on Mac and mobile.

For pull or merge request badges, sign in to your forge as the Linux user
running Graftty. Use `gh auth login` for GitHub or `glab auth login` for GitLab.
The runner image includes both commands. On a standalone host, install the
CLI for your forge and make it available on the runner service's PATH.

A container keeps the checkout and installed agents in its persistent home.
Later worktrees reuse the checkout. Update a container by replacing its image.

### Move conversations with a worktree

Right-click a worktree in the Mac sidebar (or touch and hold it on mobile) and
choose **Move Worktree to** to move that worktree and its conversations to
another paired host, or to set up the project on a host that does not have it
yet. You can also choose **Move a worktree with its conversations…** inside
**Add Worktree** or **Copy from** in project setup. **Set Up Project**
is still available for a Git-only copy. On mobile, both hosts must be directly
paired with the device.

Commit the changes you need on the destination. Graftty copies the selected
branch, checks its commit, and lists the sessions it found on the source.
Each Codex or Claude session gets its own result. **History copied** means the
destination validated and saved the native history. **Resumed** means the
destination observed the provider register the original session ID in the
new terminal. Check the individual row and destination terminal for sign-in,
runtime, or path problems. **Retry Migration** checks the sessions again.
To move a writer back, select its current host as the source.

A connected parent Mac also saves copies from delegated worktrees. For a
worktree moved from that Mac, the source picker offers **saved parent copy**
when a backup has arrived. It shows the time, Git commit observed on the runner,
and last known writer state. You can recover those bytes while the runner is
offline. Reconnect the writer's host to hand off permission to continue.

Only native session records and supported Claude subagent logs and metadata are
transferred. The conversation limit is 128 MiB. Claude persisted tool-result
files, unsupported auxiliary data, and sessions with unverifiable writers can
leave a history in the copied-only state. Antigravity and assignments without
a native session ID have individual status rows. Sign in to providers on the
destination separately.

## Prepare development tools and agents

Install the project's compilers and dependencies on Linux. The Mac setup wizard
can install missing Codex, Claude and Antigravity (`agy`) executables using
their official native installers. Installing an archive manually with `install.sh` does not install
agent tools; install them separately or use **Update Runner…** after connecting.
Authenticate Codex, Claude or Antigravity using that provider's Linux CLI. Mac credentials
and installed tools are not copied during setup.

The host prepares the selected provider's Graftty plugin when launching an agent.
To install the available provider plugins explicitly, run:

```sh
~/.local/bin/graftty-runner setup --install-agent-plugins --json
```

Use ordinary Graftty worktree, pane, and team commands inside the remote terminal.
The host exports its socket and state paths to each pane.


## Open a remote development server

Start the server in a Graftty terminal on the host. Its listening ports appear
beside that pane in the Mac sidebar. Click a port to open it in your Mac browser.
Graftty forwards through the existing authenticated connection and chooses an
unused local port, so different hosts can both run a server on port 3000.
The TCP forwarder carries HTTP and WebSocket traffic. Mac-to-Mac connections
reuse the same forwarding code over Tailcat.
The local listener closes when you disconnect from the host.

Bind the server to localhost or all interfaces. A server bound only to a specific
LAN address cannot use localhost forwarding. Ports on relayed worktrees require
a direct connection to the host that owns the worktree.

Linux setup grants the enrolled Mac permission to forward localhost ports.
For a host enrolled before this feature, update the Mac app and Linux host, then
run setup again.
Setup preserves an explicit disabled permission. On a Mac host, choose
**Settings → Devices → Port forwarding → Allow localhost** for the client.
Changing this setting disconnects that client's current session; reconnect to
use the new permission.

## Update a connected runner

1. Install Python 3 and OpenSSL on Linux for maintenance identity checks.
2. In **Remote Hosts**, choose **Update Runner…** beside the connected Linux host.
3. Review its system SSH destination and choose **Check Host**. Older saved
   hosts need an SSH destination entered once. Use an SSH config alias for custom
   SSH ports; Graftty's terminal listener is a separate endpoint.
4. Review Graftty, Codex, Claude Code and Antigravity. All start selected. Graftty becomes
   unavailable if no published release has both the architecture archive and
   checksum; you can still update agent tools.
5. If the current Graftty build is newer or cannot be compared with the release,
   explicitly select its replacement. Ordinary upgrades need no extra selection.
6. Choose **Update Selected** and review each component's result.

Graftty selects the newest published Linux release allowed by your prerelease
update setting. It verifies the saved host identity before changes and again
inside the installation lock. It also verifies that the installed user service
owns the paired host's state. Foreground hosts and services with an overridden
`ExecStart` require manual Graftty updates. Agent tool maintenance remains
available independently.

Maintenance preserves pairing, repositories, terminal sessions, service ports,
other service options, and autostart settings. It restarts the Graftty user
service and waits for reconnection. New terminal processes include
`~/.local/bin` in their tool search path.

Native Claude updates preserve its configured channel. A native Antigravity
updates itself, so maintenance only checks its version. Package-managed or
custom tools require **Replace custom Codex, Claude or Antigravity installations**; this
installs the native tool in `~/.local/bin` and may shadow another command.
Authenticate agents on Linux separately. Mac credentials are never copied.

Cancellation stops subsequent components. An interrupted SSH command can still
finish remotely, so an unknown result requires inspecting the host before
retrying. Successful components remain listed even if another component fails.

### Updating an install from before the rename

Earlier releases named the runner `graftty-host` and its service
`graftty-host.service`. **Update Runner…** converts that service to
`graftty-runner.service`, keeping its options, environment and autostart
setting, and removes the old unit so only one service runs. If the update
fails, the old service is restored as it was. `~/.local/bin/graftty-host`
keeps working as another name for `graftty-runner`.

## Check agent prerequisites

On the server, use the same account as the runner. Run these checks after setup
or when a pane opens but an agent cannot start.

```sh
graftty-runner doctor
graftty-runner doctor --json
```

Both commands exit 0 when the checked prerequisites are met and 1 for an
incomplete report. JSON includes `ready`, `environment` and `checks`. Each check
has an `id`, a `status` (`ok`, `blocked`, `optional` or `unknown`) and a `message`.
The checks leave files and services unchanged and never launch provider CLIs,
source shell profiles, inspect credentials or print environment values.

- **Directories and sockets.** Match any `--state-directory` and
  `--runtime-directory` options used with `serve`. State defaults to
  `$GRAFTTY_STATE_DIR` or `$XDG_DATA_HOME/graftty` (usually
  `~/.local/share/graftty`). The runner saves its runtime location in
  `host-config.json`. The default is `$XDG_RUNTIME_DIR/graftty` or the default
  state directory. Use private directories owned by the runner account with
  mode 0700. Verify the location before changing permissions.
- **Service.** Doctor requests status over the administration socket and
  connects to the local control socket. For systemd, inspect the user unit and
  journal below. Otherwise check the supervisor or foreground `serve` logs.
  With a stopped, unreachable or older runner, `environment: local` means tool
  checks use the invoking process and cannot establish readiness.
- **Tools.** With `environment: service`, the runner checks Git using its
  Git search path, the configured shell and zmx, and provider CLIs on the
  initial pane PATH (including `~/.local/bin` on Linux). Install the bundled
  patched zmx and at least one of `codex`, `claude` or `agy`. If a CLI works
  only in SSH, add its directory to the user unit or supervisor PATH and
  restart the runner when safe. Shell startup files and dev containers can
  change what a pane sees. Executable checks cannot verify binary compatibility
  or sign-in. Check sign-in separately for the provider you use. Missing
  forge CLIs (`gh` or `glab`) affect badges only and do not block agents.

## Inspect or restart the runner

Run these commands on Linux:

```sh
~/.local/bin/graftty-runner status --json
~/.local/bin/graftty-runner project add /absolute/path/to/repository --json
systemctl --user status graftty-runner.service
systemctl --user restart graftty-runner.service
journalctl --user -u graftty-runner.service -n 100
```

For a foreground host, run:

```sh
~/.local/bin/graftty-runner serve
```

Stop the installed service before starting a foreground instance with the same
state directory. The host rejects concurrent owners of its state.

## Retry an interrupted setup

Run **Install on Linux via SSH…** again with the same projects and branches. Completed
imports are accepted only while their recorded commit, branch, and clean working
tree still match. If you have changed the Linux checkout, choose another project
root or manage that checkout directly.

If installation succeeds but connection fails, check that the runner has
outbound internet access and CA certificates; `journalctl --user -u
graftty-runner.service` reports when it cannot listen on Tailcat. If the saved
host identity has changed, verify the cause before removing the old saved
connection and enrolling the replacement.

## Run the runner in Docker

Use `graftty-runner` to run the Linux headless host on Linux or Docker Desktop
with the WSL2 backend on Windows. The image includes `graftty-runner`, the
`graftty` CLI, the pinned Graftty-patched zmx, Bash, Git, curl, and an SSH client.
Project setup can install agent CLIs. Use a derived image for project toolchains.

Container replacement ends running terminals and agents. A persistent home
volume retains repositories, host identity, pairing, and configuration.

### Start the runner

After the first image release, run this command on the Docker host:

```sh
docker run --detach --name graftty-runner --hostname graftty-runner \
	--restart unless-stopped \
	--mount type=volume,source=graftty-runner-home,target=/home/runner \
	ghcr.io/btucker/graftty-runner:latest
```

No ports are published: the Mac reaches the runner over Tailcat, which needs
only outbound internet access from the container.

For repeatable deployments, replace `latest` with a published version tag or
image digest. Stable releases publish a version tag and `latest`. Prereleases
publish only their full version tag. Build metadata uses `_` in place of `+`,
so release `v1.2.3+build.4` has image tag `1.2.3_build.4`.
Both AMD64 and ARM64 are supported.

Check readiness:

```sh
docker inspect --format '{{.State.Health.Status}}' graftty-runner
docker exec graftty-runner graftty-runner status --json
```

Wait for `healthy`, `"running":true` and `"tailcat":true`.

### Add the runner to your Mac

Print an invite and redeem it on the Mac, as in
[Add a runner with an invite](#add-a-runner-with-an-invite):

```sh
docker exec graftty-runner graftty-runner invite
graftty remote add 'graftty-invite-1:…'
```

On a platform that shows container logs but offers no `exec`, start the
container with `--env GRAFTTY_PRINT_INVITE=1`. The runner then prints one invite
to its log at first start, while no Mac is paired. Logs are often retained, so
use this only where you control who can read them.

A container paired earlier through published ports keeps working after an
image update if you keep publishing port 8801; Macs move to Tailcat the next
time they connect.

### Add repositories and agent tools

In **Add Worktree**, select the paired container as the host. The first time
you use a project there, confirm its Git origin and choose the agents to
install. Graftty clones the project inside the persistent home volume.

You can also clone and register a checkout from the command line:

```sh
docker exec -it graftty-runner bash
git clone https://github.com/YOUR_ORG/YOUR_REPO.git /home/runner/projects/app
graftty-runner project add /home/runner/projects/app --json
```

Authenticate Git and agent providers inside the runner. Host credentials are
not copied into the image. The home volume contains those local credentials
after sign-in, so retain it as private application data.

The runner uses UID and GID `10001`. For bind mounts, give that user access to
the mounted files. On WSL2, keep repositories in the Linux filesystem or use
the named home volume to avoid Windows filesystem overhead.

To include a project's compilers and agent executables, build a derived image:

```dockerfile
FROM ghcr.io/btucker/graftty-runner:latest
USER root
RUN apt-get update && apt-get install -y --no-install-recommends build-essential \
	&& rm -rf /var/lib/apt/lists/*
# Install agent executables here using their official Linux installers.
USER runner
```

Install executables under `/usr/local` or another image directory outside
`/home/runner`. An existing home volume hides files installed there by a newer
image. Keep provider authentication out of Docker build layers.

### Update the runner

Finish or save running work before replacing the container. Pull the selected
image tag, stop and remove the container, then repeat the startup command with
the same home volume. Do not remove the volume.

Use image replacement for base system updates. The Mac’s **Update Runner…**
flow manages a systemd installation. Container runners have their own controls.

The runner's Tailcat identity lives in the home volume, so replacing the
container keeps its address and every paired Mac reconnects without a new invite.
Container restart, Docker engine shutdown, WSL termination, and Windows reboot
end live processes. Docker's restart policy starts a new host process afterward.

### Update container runners from a Mac

In **Settings → Devices → This Mac connects to**, find the connected Linux
runner and select **Automatically update runner**. **Update Now** queues a
single check without changing that setting. The Mac needs terminal and
worktree control. Older images need a one-time replacement with a supported
stable image using the same home volume before these controls appear.

The setting defaults to off and lives in the runner’s home volume. With it
enabled, the running container checks GitHub for a newer stable Graftty Linux
bundle on startup and hourly, even when the Mac is offline. This works with
WSLC, Docker and Podman without installing a host task or sharing an engine
socket. A check waits for all Graftty panes to close, including idle shells.
The runner checks again after downloading and verifying the SHA-256 checksum.

On images with Claude update support, both checks also run `claude update`
for an existing native Claude Code install, even when Graftty is current.
Project setup selects Claude’s stable channel. Updates follow the channel
configured on the runner. Custom launchers and package-managed installs
are left alone. Set `DISABLE_AUTOUPDATER=1` to skip automatic Claude checks
or `DISABLE_UPDATES=1` to skip manual Claude checks as well. A Claude
failure appears in the container logs and the update status. Graftty can
still upgrade independently.

This check runs in the image supervisor. To add it to an older container,
replace the image once and reuse the home volume. To update a native
installation directly, run `claude update` in a runner shell and start a
new Claude session.

During installation the runner briefly disconnects. If the new runner fails
to start, reports a different repository count or loses its existing Tailcat
listener, the supervisor switches back to the previous bundle. This cannot
undo data migrations. Keep a separate backup of your home volume.

The bundle includes Graftty, its CLI and zmx. It survives container restarts.
Recreating the container starts from the version baked into its image, so use
a current image when replacing it. Replace the image to update the supervisor
or OS packages. If you previously installed the WSLC scheduled task below,
disable it before enabling automatic updates from the Mac.

### Automatic image updates on Windows with WSLC

For a standard `wslc.exe` deployment, run this once from the checkout in
PowerShell as the Windows user who runs the container. Save your work first.

```powershell
.\scripts\windows\Update-GrafttyWSLC.ps1 -Install
```

The installer copies the script to `%LOCALAPPDATA%\Graftty` and registers a
limited, interactive-user task in Task Scheduler. It starts in one minute and
checks hourly while you are signed in. Each scheduled run has a 30-minute
limit. Windows PowerShell must allow the installed script to run under your
account’s execution policy. Run the script without `-Install` for
one foreground update. Disable or delete **Graftty WSLC updates (your SID)**
in Task Scheduler to stop automatic updates.

Use this only with the stock `ghcr.io/btucker/graftty-runner:latest` image,
container and hostname `graftty-runner`, and the single writable named volume
`graftty-runner-home` at `/home/runner`. The task recreates that exact setup.
Use manual updates for custom run flags, port mappings, sidecar networking,
or data stored outside the volume.

The updater leaves stopped containers alone. It waits for zero live Graftty
panes, pulls the stable tag, compares image IDs, then checks for panes again.
An idle shell in a Graftty pane still counts. Independent `wslc exec` sessions
and background jobs outside Graftty can be interrupted by replacement.

After shutdown, the updater archives `state.json` and its worktree history
together in `~/.local/share/graftty/pre-update.tar` on the home volume.
Each update replaces this one backup. It contains private history. Keep a
separate backup of the volume. The replacement must report live status and
the original repository count. If Tailcat was listening before the update,
the updater also waits up to 30 seconds for the listener to return. If a check
fails, the updater attempts to start the prior image with the same volume. Image rollback does not undo data migrations.

### Build and validate an image locally

Build an archive on Linux with `scripts/linux/package.sh`, or download the
architecture-matched archive and checksum from a trusted Graftty release.
Verify the checksum before building:

```sh
cd /path/to/downloads
sha256sum -c graftty-linux-VERSION-aarch64.tar.gz.sha256
cd /path/to/graftty
scripts/linux/runner/build.sh /path/to/downloads/graftty-linux-VERSION-aarch64.tar.gz
scripts/linux/runner/smoke-test.sh graftty-runner:local
```

Use `x86_64` in the filename for AMD64. The build script selects the matching
Docker platform and creates a temporary build context containing only the
archive, supervisor and Dockerfile. The smoke test checks non-root startup, both listeners,
terminal input and output, graceful shutdown, and persistence after replacement.

Release automation publishes `ghcr.io/btucker/graftty-runner` after the Mac
release and Linux archive checks pass. It uses the workflow's `GITHUB_TOKEN`
with `packages: write`; no Docker Hub credential is needed.

To publish an image for an existing release, run **Publish runner from an
existing release** in GitHub Actions on `main`. Enter the published release tag,
such as `v0.8.0`. This workflow downloads and verifies that release's Linux
archives, tests both images, and publishes their manifest without a Mac release.
Publishing a stable version also updates `latest`, so select the newest stable
release when publishing manually.

After the first publication,
[make the GitHub package public](https://docs.github.com/en/packages/learn-github-packages/configuring-a-packages-access-control-and-visibility)
to allow anonymous pulls.
