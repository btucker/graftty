import Foundation

struct LinuxHostRepositorySnapshot: Sendable {
    let branch: String
    let commit: String
    let origin: String?
    let importKey: String
    var author = RemoteProjectEnvironment.Author()
    var shallowCommits: [String] = []
}

/// Scripts run by system OpenSSH. User-controlled values enter only as quoted
/// shell words. Paths use the authenticated user's permissions, never sudo.
enum LinuxHostScripts {
    static func quote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The installed runner launcher. Installs from before the rename have
    /// only `graftty-host`, which a Mac can still inspect and update. printf,
    /// unlike sh's echo, leaves backslashes in the home path intact.
    static let runnerCommand = #""$(if [ -x "$HOME/.local/bin/graftty-runner" ]; then printf %s "$HOME/.local/bin/graftty-runner"; else printf %s "$HOME/.local/bin/graftty-host"; fi)""#

    static let detect = """
    set -eu
    test "$(uname -s)" = Linux || { echo 'GRAFTTY_MISSING:Linux kernel' >&2; exit 70; }
    for tool in git python3 systemctl loginctl id mktemp sha256sum flock bash timeout mv cp readlink awk grep; do
      command -v "$tool" >/dev/null 2>&1 || { echo "GRAFTTY_MISSING:$tool" >&2; exit 70; }
    done
    systemctl --user show-environment >/dev/null 2>&1 || { echo 'GRAFTTY_MISSING:systemd-user-session' >&2; exit 70; }
    mv --version 2>/dev/null | grep -q 'GNU coreutils' || { echo 'GRAFTTY_MISSING:GNU coreutils' >&2; exit 70; }
    ID=unknown
    VERSION_ID=unknown
    if test -r /etc/os-release; then . /etc/os-release; fi
    printf '%s\\n' "$ID" "${VERSION_ID:-unknown}" "$(uname -m)" "$HOME" "${XDG_DATA_HOME:-$HOME/.local/share}"
    """

    static func install(staging: String, archiveURL: URL?, maintenanceInstaller: String? = nil, maintenancePreflight: String? = nil) -> String {
        let download: String
        if let archiveURL {
            download = """
            command -v curl >/dev/null 2>&1 || { echo 'GRAFTTY_MISSING:curl' >&2; exit 70; }
            curl --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 300 --output archive.tar.gz \(quote(archiveURL.absoluteString)) \\
              || { code=$?; echo 'GRAFTTY_RELEASE_DOWNLOAD_FAILED' >&2; exit "$code"; }
            curl --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 60 --output archive.sha256 \(quote(archiveURL.absoluteString + ".sha256")) \\
              || { code=$?; echo 'GRAFTTY_RELEASE_DOWNLOAD_FAILED' >&2; exit "$code"; }
            expected=$(awk 'NR == 1 {print $1}' archive.sha256)
            test "${#expected}" = 64 || { echo 'Invalid release checksum' >&2; exit 71; }
            printf '%s  archive.tar.gz\\n' "$expected" | sha256sum --check -
            """
        } else {
            download = ""
        }
        return """
        set -eu
        umask 077
        cd \(quote(staging))
        \(download)
        \(releaseExtraction)
        { test -f unpacked/install.sh && test ! -L unpacked/install.sh; } || { echo 'Linux archive is missing a regular install.sh' >&2; exit 71; }
        test -e unpacked/bin/graftty-runner || { echo 'GRAFTTY_ARCHIVE_PREDATES_RUNNER: this Linux archive predates graftty-runner; choose a newer release' >&2; exit 71; }
        for binary in graftty-runner graftty zmx; do
          if test "$binary" = zmx; then argument=--version; else argument=--help; fi
          if timeout --kill-after=1 15 "unpacked/bin/$binary" "$argument" > compatibility.log 2>&1; then
            :
          else
            code=$?
            echo "GRAFTTY_INCOMPATIBLE:$binary (exit status $code)" >&2
            cat compatibility.log >&2
            exit 71
          fi
        done
        \(maintenanceInstaller == nil ? ensureLinger : "")
        \(maintenanceInstaller == nil ? selectBindAddress : "")
        \(maintenanceInstaller.map { "printf '%s' " + quote($0) + " > unpacked/install.sh" } ?? "")
        \(maintenancePreflight.map { "printf '%s' " + quote($0) + " > preflight.sh" } ?? "")
        \(maintenancePreflight == nil ? "" : "GRAFTTY_MAINTENANCE_PREFLIGHT_FILE=\"$PWD/preflight.sh\" ")/bin/bash unpacked/install.sh \(maintenanceInstaller == nil ? "--bind-address \"$bind_address\" --ssh-port 8801 --http-port 8800" : "--maintenance")
        """
    }

    // Keep this extractor in sync with scripts/linux/install-runner.sh.
    private static let releaseExtraction = """
    python3 -I - archive.tar.gz unpacked <<'GRAFTTY_EXTRACT' || exit 71
    import shutil
    import sys
    import tarfile
    from collections import deque
    from pathlib import Path, PurePosixPath

    def validate_link(path, target, members):
        resolved = list(path.parent.parts)
        remaining = deque(PurePosixPath(target).parts)
        followed = 1
        while remaining:
            component = remaining.popleft()
            if component == "..":
                if not resolved:
                    raise ValueError("symlink target escapes the archive")
                resolved.pop()
                continue
            resolved.append(component)
            member = members.get(PurePosixPath(*resolved))
            if member is not None and member.issym():
                followed += 1
                if followed > 40:  # Linux's limit for a single path lookup.
                    raise ValueError("symlink chain is too long or forms a loop")
                resolved.pop()
                remaining.extendleft(reversed(PurePosixPath(member.linkname).parts))

    def unpack(archive, root):
        with tarfile.open(archive, "r:gz") as bundle:
            members = {}
            expanded = 0
            for member in bundle:
                path = PurePosixPath(member.name)
                if not member.name or path.is_absolute() or ".." in path.parts or path in members:
                    raise ValueError("invalid or duplicate member path")
                if not (member.isfile() or member.isdir() or member.issym()):
                    raise ValueError("unsupported member type")
                if member.mode & 0o6000:
                    raise ValueError("setuid or setgid permissions")
                if not path.parts and not member.isdir():
                    raise ValueError("archive root must be a directory")
                if member.issym() and (not member.linkname or member.linkname.startswith("/")):
                    raise ValueError("invalid symlink target")
                members[path] = member
                if member.size < 0:
                    raise ValueError("invalid member size")
                expanded += member.size
                if len(members) > 100_000 or expanded > 4 * 1024**3:
                    raise ValueError("archive exceeds the entry or expanded-size limit")

            for path, member in members.items():
                for parent in path.parents:
                    if parent in members and not members[parent].isdir():
                        raise ValueError("member nested below a non-directory")
                if member.issym():
                    validate_link(path, member.linkname, members)

            # Write files before creating any symlinks.
            root.mkdir(mode=0o700)
            for path, member in members.items():
                destination = root / path
                if member.isdir():
                    destination.mkdir(parents=True, exist_ok=True)
                elif member.isfile():
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    with bundle.extractfile(member) as source, destination.open("xb") as output:
                        shutil.copyfileobj(source, output)
                    destination.chmod(0o600 | (member.mode & 0o755))

            for path, member in members.items():
                if member.issym():
                    destination = root / path
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    destination.symlink_to(member.linkname)

    try:
        unpack(sys.argv[1], Path(sys.argv[2]).absolute())
    except (EOFError, OSError, ValueError, tarfile.TarError) as error:
        sys.exit(f"Unsafe Linux archive: {error}")
    GRAFTTY_EXTRACT
    """

    /// Sets `bind_address` for a fresh install of the unpacked archive. A
    /// runner that listens on Tailcat needs no inbound port, so it binds
    /// loopback. An archive that predates Tailcat has no invite subcommand and
    /// is reached directly, so it keeps listening on all interfaces.
    static let selectBindAddress = """
    if unpacked/bin/graftty-runner invite --help >/dev/null 2>&1; then bind_address=127.0.0.1; else bind_address=0.0.0.0; fi
    """

    /// The user manager must survive the provisioning SSH connection closing.
    /// Never request interactive authorization or change another user's setting.
    static let ensureLinger = """
    linger_user=$(id -un)
    linger_required() {
      echo "GRAFTTY_LINGER_REQUIRED:$linger_user" >&2
      echo "Ask the host administrator to run: sudo loginctl enable-linger $linger_user" >&2
      if test -s linger.log; then cat linger.log >&2; fi
      exit 74
    }
    linger=$(timeout --kill-after=1 5 loginctl show-user --property=Linger --value -- "$linger_user" 2>/dev/null) || linger=no
    if test "$linger" != yes; then
      if ! timeout --kill-after=1 15 loginctl --no-ask-password enable-linger -- "$linger_user" > linger.log 2>&1; then
        linger_required
      fi
      linger=$(timeout --kill-after=1 5 loginctl show-user --property=Linger --value -- "$linger_user" 2>/dev/null) || linger=no
      test "$linger" = yes || linger_required
    fi
    """

    static func importRepository(bundle: String, destination: String, snapshot: LinuxHostRepositorySnapshot) -> String {
        let marker = "\(snapshot.importKey)\n\(snapshot.commit)\n\(snapshot.branch)\n"
        let git = "git " + GitRunner.arguments([]).map(quote).joined(separator: " ")
        let hasShallow = !snapshot.shallowCommits.isEmpty
        let originSetup: String
        if hasShallow {
            originSetup = snapshot.origin.map { "git -C \"$stage/repository\" remote add -- origin \(quote($0))" } ?? ""
        } else {
            originSetup = snapshot.origin.map { "git -C \"$stage/repository\" remote set-url -- origin \(quote($0))" }
                ?? "git -C \"$stage/repository\" remote remove origin"
        }
        let populateRepository: String
        if hasShallow {
            let objectFormat = snapshot.commit.count == 64 ? "sha256" : "sha1"
            let shallowBody = snapshot.shallowCommits.joined(separator: "\n") + "\n"
            populateRepository = """
            \(git) init --object-format=\(objectFormat) "$stage/repository"
            printf '%s' \(quote(shallowBody)) > "$stage/repository/.git/shallow"
            \(git) -C "$stage/repository" bundle verify \(quote(bundle))
            \(git) -C "$stage/repository" fetch --update-head-ok --no-tags --no-recurse-submodules -- \(quote(bundle)) 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*'
            \(git) -C "$stage/repository" symbolic-ref HEAD \(quote("refs/heads/" + snapshot.branch))
            GIT_LFS_SKIP_SMUDGE=1 \(git) -C "$stage/repository" reset --hard HEAD
            test "$(git -C "$stage/repository" rev-parse HEAD)" = \(quote(snapshot.commit))
            """
        } else {
            populateRepository = """
            \(git) clone --no-hardlinks --branch \(quote(snapshot.branch)) -- \(quote(bundle)) "$stage/repository"
            test "$(git -C "$stage/repository" rev-parse HEAD)" = \(quote(snapshot.commit))
            # clone puts nonselected heads under refs/remotes/origin. Materialize
            # all original local branches before removing or repointing that remote.
            git bundle list-heads \(quote(bundle)) > "$stage/heads"
            while IFS=' ' read -r commit ref; do
              case "$ref" in
                refs/heads/*) git -C "$stage/repository" update-ref "$ref" "$commit" ;;
              esac
            done < "$stage/heads"
            """
        }
        func setAuthor(in directory: String) -> String {
            snapshot.author.entries.map { key, value in
                let prefix = "git -C \"" + directory + "\" config"
                let authorKey = key.replacingOccurrences(of: "user.", with: "author.")
                return """
                \(prefix) --local --replace-all -- \(key) \(quote(value))
                if \(prefix) --get \(authorKey) >/dev/null; then
                  \(prefix) --local --replace-all -- \(authorKey) \(quote(value))
                fi
                """
            }.joined(separator: "\n")
        }
        // Ubuntu's GNU mv -T --no-clobber publishes the prepared directory
        // without nesting it into, or replacing, a concurrently created path.
        return """
        set -eu
        umask 077
        destination=\(quote(destination))
        parent=$(dirname "$destination")
        mkdir -p "$parent"
        lock="$destination.graftty-import-lock"
        mkdir "$lock" 2>/dev/null || { echo "GRAFTTY_IMPORT_LOCKED:$lock" >&2; exit 73; }
        stage=$(mktemp -d "$parent/.graftty-import.XXXXXXXX")
        cleanup() { rm -rf "$stage"; rmdir "$lock"; }
        trap cleanup EXIT
        trap 'exit 130' HUP INT TERM
        printf '%s' \(quote(marker)) > "$stage/expected"
        if test -e "$destination" || test -L "$destination"; then
          test ! -L "$destination" && test -d "$destination/.git" && test ! -L "$destination/.git" &&
          cmp -s "$stage/expected" "$destination/.git/graftty-import" &&
          test "$(git -C "$destination" rev-parse HEAD)" = \(quote(snapshot.commit)) &&
          test "$(git -C "$destination" symbolic-ref --short HEAD)" = \(quote(snapshot.branch)) &&
          status=$(\(git) -C "$destination" status --porcelain --untracked-files=all --ignored) &&
          test -z "$status" || {
            echo "GRAFTTY_REPOSITORY_CONFLICT:$destination" >&2; exit 72;
          }
          \(setAuthor(in: "$destination"))
          exit 0
        fi
        \(populateRepository)
        \(originSetup)
        \(setAuthor(in: "$stage/repository"))
        cp "$stage/expected" "$stage/repository/.git/graftty-import"
        mv -T --no-clobber "$stage/repository" "$destination"
        test ! -d "$stage/repository" || { echo "GRAFTTY_REPOSITORY_CONFLICT:$destination" >&2; exit 72; }
        """
    }
}
