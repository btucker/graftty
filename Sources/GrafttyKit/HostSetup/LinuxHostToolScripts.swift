import Foundation

public enum LinuxHostComponent: String, Codable, CaseIterable, Sendable, Identifiable {
    case graftty, codex, claude, antigravity
    public var id: String { rawValue }
    public var title: String {
        switch self { case .graftty: "Graftty"; case .codex: "Codex"; case .claude: "Claude Code"; case .antigravity: "Antigravity" }
    }
    /// The agent provider this component installs, or nil for Graftty itself.
    public var agent: TeamHookRuntime? {
        switch self { case .graftty: nil; case .codex: .codex; case .claude: .claude; case .antigravity: .antigravity }
    }
}

/// Official native installers support Linux x86_64 and ARM64 without Node.
/// https://github.com/openai/codex, https://code.claude.com/docs/en/setup and
/// https://antigravity.google/cli/install.sh
enum LinuxHostToolScripts {
    static func install(_ component: LinuxHostComponent, onlyIfMissing: Bool = false, replaceCustom: Bool = false) -> String {
        guard let agent = component.agent else { preconditionFailure("Graftty is not an agent tool") }
        let name = agent.executable
        let url: String, shell: String, environment: String, nativeRoot: String
        switch agent {
        case .codex:
            url = "https://chatgpt.com/codex/install.sh"; shell = "/bin/sh"
            environment = "CODEX_INSTALL_DIR=\"$HOME/.local/bin\" "
            nativeRoot = "${CODEX_HOME:-$HOME/.codex}/packages/standalone"
        case .claude:
            url = "https://claude.ai/install.sh"; shell = "/bin/bash"; environment = ""
            nativeRoot = "$HOME/.local/share/claude/versions"
        case .antigravity:
            // The installer copies agy into ~/.local/bin, and agy updates itself.
            url = "https://antigravity.google/cli/install.sh"; shell = "/bin/bash"; environment = ""
            nativeRoot = "$HOME/.local/bin"
        }
        let nativeUpdate: String
        switch agent {
        case .claude: nativeUpdate = "timeout --kill-after=5 300 \"$existing\" update\ntimeout --kill-after=1 15 \"$existing\" --version\nexit 0"
        case .antigravity: nativeUpdate = "timeout --kill-after=1 15 \"$existing\" --version\nexit 0"
        case .codex: nativeUpdate = ":"
        }
        // The Antigravity installer keeps any existing ~/.local/bin/agy, so a
        // replacement first removes a link there to the custom build.
        let replacement = agent == .antigravity
            ? ": # Explicitly selected replacement\nif test -L \"$HOME/.local/bin/agy\"; then rm -f -- \"$HOME/.local/bin/agy\"; fi"
            : ": # Explicitly selected replacement"
        let existing = """
        existing=$(command -v \(name) || true)
        if test -n "$existing"; then
          target=$(readlink -f -- "$existing")
          native_root=$(readlink -m -- "\(nativeRoot)")
          case "$target" in
            "$native_root"/*)
              \(nativeUpdate) ;;
            *) \(replaceCustom ? replacement : "echo 'Existing \(name) is a custom or package-managed install. Select Replace custom installation to install the native tool in ~/.local/bin, or update it with its package manager.' >&2; exit 75") ;;
          esac
        fi
        """
        return """
        set -eu
        export PATH="$HOME/.local/bin:$PATH"
        \(onlyIfMissing ? "if command -v \(name) >/dev/null 2>&1; then timeout --kill-after=1 15 \(name) --version; exit 0; fi" : "")
        \(component == .claude ? "test \"${DISABLE_UPDATES:-}\" != 1 && test \"${DISABLE_UPDATES:-}\" != true || { echo 'Claude updates are disabled by DISABLE_UPDATES' >&2; exit 75; }" : "")
        \(existing)
        command -v curl >/dev/null 2>&1 || { echo 'Install curl on the Linux host first' >&2; exit 70; }
        umask 077
        tool_stage=$(mktemp -d)
        trap 'rm -rf -- "$tool_stage"' EXIT
        trap 'exit 130' HUP INT TERM
        curl --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 60 --output "$tool_stage/install.sh" \(LinuxHostScripts.quote(url))
        \(environment)timeout --kill-after=5 300 \(shell) "$tool_stage/install.sh"
        timeout --kill-after=1 15 "$HOME/.local/bin/\(name)" --version
        """
    }
}
