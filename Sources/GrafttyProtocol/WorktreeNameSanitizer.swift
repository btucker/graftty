import Foundation

/// Replaces characters that are unsafe in worktree directory names or git
/// branch refs with a single `-`. Used by the "Add Worktree" sheet to
/// filter user input as they type, so a user pasting `my feature/foo!`
/// ends up with the valid identifier `my-feature-foo-` rather than a
/// later `git worktree add` failure.
///
/// Lives in `GrafttyProtocol` (not `GrafttyKit`) so the Mac sheet, the
/// web client's `sanitizeWorktreeName` port, and the iOS "Add worktree"
/// sheet all resolve the same byte-identical name for the same user
/// input — a name typed on any client must round-trip to the same
/// on-disk path the server creates (IOS-1.3 / WEB-7.6).
///
/// The allowed set is intentionally narrow and ASCII-only:
/// `A-Z a-z 0-9 . _ - /`. This is a subset of what both macOS paths and
/// `git check-ref-format` accept, so a sanitized name is valid for both.
/// `/` is permitted because it's the conventional branch-namespace
/// separator (`feature/foo`, `user/x/y`); for worktree paths it produces
/// a nested `.worktrees/<ns>/<leaf>` directory, which `git worktree add`
/// creates on our behalf.
///
/// We do not trim leading/trailing dashes — doing so mid-type would
/// swallow the pending separator and corrupt the next keystroke; callers
/// trim on submit instead. We also do not pre-validate the ref-format
/// rules git already owns (`//`, leading/trailing `/`, components starting
/// with `.`): git reports those at submit time and we surface its stderr.
public enum WorktreeNameSanitizer {

    public static func sanitize(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var lastWasDash = false
        for scalar in input.unicodeScalars {
            let produceDash: Bool
            if isAllowed(scalar) {
                if scalar == "-" {
                    produceDash = true
                } else {
                    result.unicodeScalars.append(scalar)
                    lastWasDash = false
                    continue
                }
            } else {
                produceDash = true
            }
            if produceDash && !lastWasDash {
                result.append("-")
                lastWasDash = true
            }
        }
        return result
    }

    /// Sanitize `input` like `sanitize(_:)` but for the "full-replacement"
    /// path (pasted selection → pre-fill) rather than mid-type. Truncates to
    /// `maxLength` characters and trims leading/trailing `-`, `.`, `_` so no
    /// dangling separator from truncation or from an edge non-allowed char
    /// survives to the UI. Returns `""` when the sanitized result is empty.
    public static func sanitizeForPrefill(_ input: String, maxLength: Int = 100) -> String {
        let sanitized = sanitize(input)
        let truncated = String(sanitized.unicodeScalars.prefix(maxLength))
        return truncated.trimmingCharacters(in: prefillEdgeTrimSet)
    }

    /// Restore the exact Git ref even when its old checkout name is
    /// unsupported, contains only non-ASCII characters, or has been reused.
    public static func restoreName(_ preferred: String, occupied: Set<String> = []) -> String {
        let components = preferred.split(separator: "/").map {
            trimForSubmit(sanitize(String($0)))
        }.filter { !$0.isEmpty }
        let base = components.isEmpty ? "restored" : components.joined(separator: "/")
        var name = base
        var suffix = 2
        while occupied.contains(name) {
            name = "\(base)-\(suffix)"
            suffix += 1
        }
        return name
    }

    private static let prefillEdgeTrimSet = CharacterSet(charactersIn: "-._")

    private static func isAllowed(_ s: Unicode.Scalar) -> Bool {
        switch s {
        case "A"..."Z", "a"..."z", "0"..."9":
            return true
        case ".", "_", "-", "/":
            return true
        default:
            return false
        }
    }

    /// Characters stripped from either end when finalizing submission.
    /// We don't trim as-you-type (it swallows the separator between the
    /// current word and the next keystroke) but leading/trailing `-` or
    /// `.` in the final name is never what the user wants, and git
    /// rejects a leading `.` anyway.
    public static let submitTrimCharacters: CharacterSet = {
        var set = CharacterSet.whitespaces
        set.insert(charactersIn: "-.")
        return set
    }()

    public static func trimForSubmit(_ s: String) -> String {
        s.trimmingCharacters(in: submitTrimCharacters)
    }
}
