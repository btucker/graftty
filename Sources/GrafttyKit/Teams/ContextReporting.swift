import Foundation
import GrafttyProtocol

public enum ContextReporting {
    // One day allows overnight breaks. A silent Stop must never renew this window.
    static func required(brief: WorktreeBrief?, confirmedAt: Double?, now: Date) -> Bool {
        guard let brief else { return true }
        let latest = max(brief.updatedAt, confirmedAt ?? -.infinity)
        return now.timeIntervalSinceReferenceDate - latest >= 24 * 60 * 60
    }

    /// Only attribute successful provider writes to the calling session. Git status
    /// also includes pre-existing edits and concurrent work in the same checkout.
    public static func changedFiles(_ payload: [String: Any]) -> Bool {
        guard let name = payload["tool_name"] as? String else { return false }
        let response = payload["tool_response"] as? [String: Any]
        guard response?["success"] as? Bool != false, response?["is_error"] as? Bool != true,
              response?["error"] == nil else { return false }
        switch name.lowercased() {
        case "edit", "write", "multiedit", "notebookedit", "apply_patch", "functions.apply_patch":
            return true
        default:
            return false
        }
    }
}
