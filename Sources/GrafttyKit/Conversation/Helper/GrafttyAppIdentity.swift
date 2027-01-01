#if os(macOS)
import Darwin
import Foundation
import Security

public enum GrafttyAppIdentity {
    enum HelperSignature: Equatable { case team(String), noTeam, unreadable }

    private static let strictChecks = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)

    public static func isGrafttyApp(_ token: audit_token_t, helperBundle: URL) -> Bool {
        isGrafttyApp(token, helperBundle: helperBundle, helperSignature: ownSignature())
    }

    static func isGrafttyApp(_ token: audit_token_t, helperBundle: URL, helperSignature: HelperSignature) -> Bool {
        guard let process = runningCode(token) else { return false }
        switch helperSignature {
        case .team(let team):
            guard let appOfTeam = requirement(
                "anchor apple generic and identifier \"com.graftty.app\" and certificate leaf[subject.OU] = \"\(team)\""
            ) else { return false }
            return isUnchanged(process, meeting: appOfTeam)
        case .noTeam:
            guard isUnchanged(process, meeting: nil), let app = storedCode(at: helperBundle),
                  let expected = codeHash(app), let program = storedCode(of: process) else { return false }
            return codeHash(program) == expected
        case .unreadable:
            return false
        }
    }

    /// Read this when the helper starts. An app update replaces the file it is
    /// read from, while the helper keeps running.
    static func ownSignature() -> HelperSignature {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              let stored = storedCode(of: code), let information = signingInformation(stored) else { return .unreadable }
        return (information[kSecCodeInfoTeamIdentifier] as? String).map(HelperSignature.team) ?? .noTeam
    }

    private static func runningCode(_ token: audit_token_t) -> SecCode? {
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess else { return nil }
        return code
    }

    private static func isUnchanged(_ process: SecCode, meeting requirement: SecRequirement?) -> Bool {
        guard SecCodeCheckValidity(process, [], requirement) == errSecSuccess,
              let stored = storedCode(of: process) else { return false }
        return SecStaticCodeCheckValidity(stored, strictChecks, requirement) == errSecSuccess
    }

    private static func storedCode(of process: SecCode) -> SecStaticCode? {
        var code: SecStaticCode?
        guard SecCodeCopyStaticCode(process, [], &code) == errSecSuccess else { return nil }
        return code
    }

    private static func storedCode(at bundle: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess else { return nil }
        return code
    }

    private static func requirement(_ text: String) -> SecRequirement? {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    private static func codeHash(_ code: SecStaticCode) -> Data? {
        signingInformation(code)?[kSecCodeInfoUnique] as? Data
    }

    private static func signingInformation(_ code: SecStaticCode) -> [CFString: Any]? {
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess else { return nil }
        return information as? [CFString: Any]
    }
}
#endif
