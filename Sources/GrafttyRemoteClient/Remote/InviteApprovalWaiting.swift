import Foundation
import GrafttyProtocol

/// What a device shows while a Mac host is asked to accept it.
///
/// @spec REMOTE-34.10
/// When redeeming a Mac host's invite, the application shall show the verification code and wait for the host to accept, and when redeeming a runner's invite it shall do neither.
public struct InviteApprovalWaiting: Equatable, Sendable {
    public let hostName: String
    public let code: String

    public init(hostName: String, code: String) {
        self.hostName = hostName
        self.code = code
    }

    public var title: String { "Waiting for \(hostName) to accept…" }
    public var instruction: String { "Open Settings → Devices on \(hostName) and check that it shows this code:" }
    public var codeDisplay: String { PairingVerificationCode.display(code) }
}
