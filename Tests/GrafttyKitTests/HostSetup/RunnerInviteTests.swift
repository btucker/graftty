import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct RunnerInviteTests {
    private static let identity = LinuxHostIdentity(deviceID: "runner-id", displayName: "Build Box",
        publicKey: Data(repeating: 7, count: 32).base64EncodedString(), port: 8801)

    private static func invite(secret: Data = Data(repeating: 9, count: 32)) -> RunnerInvite {
        RunnerInvite(identity: identity, endpoint: TailcatEndpoint(address: "fixture-address-\(UUID().uuidString)", port: 8801),
                     secret: secret, expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
    }

    @Test("@spec REMOTE-33.7: When a runner invite is encoded and parsed, the application shall recover the runner identity, Tailcat endpoint, secret, and expiry.")
    func roundTrips() throws {
        let invite = Self.invite()
        let line = invite.encoded()
        #expect(line.hasPrefix(RunnerInvite.prefix))
        #expect(!line.contains { $0.isWhitespace })
        #expect(try RunnerInvite(parsing: "  " + line + "\n") == invite)
        #expect(RunnerInvite.looksLikeInvite(line))
        #expect(!String(describing: invite).contains(invite.endpoint.address))
        #expect(!String(describing: invite).contains(invite.secret.base64EncodedString()))
    }

    @Test(arguments: ["", "ssh user@host", "graftty-invite-1:", "graftty-invite-1:%%%%", "graftty-invite-2:abc"])
    func rejectsMalformedText(_ text: String) {
        #expect(throws: RunnerInviteError.malformed) { try RunnerInvite(parsing: text) }
    }

    @Test func rejectsTruncatedOrShortSecret() {
        let line = Self.invite().encoded()
        #expect(throws: RunnerInviteError.malformed) { try RunnerInvite(parsing: String(line.dropLast(8))) }
        #expect(throws: RunnerInviteError.malformed) { try RunnerInvite(parsing: Self.invite(secret: Data(repeating: 1, count: 31)).encoded()) }
    }

    /// Only a Mac or a Linux runner issues invites; any other host kind is not
    /// an invite this application wrote.
    @Test("@spec REMOTE-33.34: If an invite names an iPhone or iPad as its host, then the application shall reject the invite as malformed.", arguments: [RemoteDeviceKind.iphone, .ipad])
    func rejectsAnInviteFromAPhoneOrTablet(_ kind: RemoteDeviceKind) {
        let invite = RunnerInvite(identity: Self.identity, endpoint: TailcatEndpoint(address: "fixture-address", port: 8801),
                                  secret: Data(repeating: 9, count: 32), expiresAt: Date(timeIntervalSince1970: 1_900_000_000),
                                  hostKind: kind)
        #expect(throws: RunnerInviteError.malformed) { try RunnerInvite(parsing: invite.encoded()) }
    }

    @Test("@spec REMOTE-33.35: When an invite names a Mac or Linux host, the application shall accept it and keep that host kind.", arguments: [RemoteDeviceKind.mac, .linux])
    func acceptsAnInviteFromAMacOrRunner(_ kind: RemoteDeviceKind) throws {
        let invite = RunnerInvite(identity: Self.identity, endpoint: TailcatEndpoint(address: "fixture-address", port: 8801),
                                  secret: Data(repeating: 9, count: 32), expiresAt: Date(timeIntervalSince1970: 1_900_000_000),
                                  hostKind: kind)
        #expect(try RunnerInvite(parsing: invite.encoded()).effectiveHostKind == kind)
    }

    @Test func enrollmentTokenRoundTripsThroughTheUsername() throws {
        let token = RunnerEnrollmentToken(secret: Data(repeating: 4, count: 32), deviceID: "mac-id", displayName: "My Mac")
        #expect(token.username.hasPrefix(RunnerEnrollmentToken.prefix))
        #expect(RunnerEnrollmentToken(username: token.username) == token)
        #expect(RunnerEnrollmentToken(username: "graftty") == nil)
    }

    @Test func inviteBookRedeemsEachSecretOnce() {
        let book = RunnerInviteBook()
        let issued = book.issue()
        #expect(issued.secret.count == RunnerInviteBook.secretLength)
        #expect(!book.redeem(Data(repeating: 0, count: 32)))
        #expect(book.redeem(issued.secret))
        #expect(!book.redeem(issued.secret))
    }

    @Test func inviteBookRefusesAnExpiredSecret() {
        let clock = Clock()
        let book = RunnerInviteBook(now: { clock.now })
        let issued = book.issue(lifetime: 3600)
        clock.now = clock.now.addingTimeInterval(3601)
        #expect(!book.redeem(issued.secret))
    }

    @Test func enrollmentTokenCarriesAnOptionalSixteenByteNonce() throws {
        let nonce = RunnerEnrollmentToken.makeNonce()
        #expect(nonce.count == 16)
        #expect(nonce != RunnerEnrollmentToken.makeNonce())
        let token = RunnerEnrollmentToken(secret: Data(repeating: 4, count: 32), deviceID: "mac-id", displayName: "My Mac", nonce: nonce)
        #expect(RunnerEnrollmentToken(username: token.username)?.nonce == nonce)
        let short = RunnerEnrollmentToken(secret: Data(repeating: 4, count: 32), deviceID: "mac-id", displayName: "My Mac",
                                          nonce: Data(repeating: 1, count: 15))
        #expect(RunnerEnrollmentToken(username: short.username) == nil)
    }

    @Test func inviteBookBindsAnApprovedSecretToOneKeyAndDevice() throws {
        let clock = Clock()
        let book = RunnerInviteBook(now: { clock.now })
        let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32))
        let other = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 2, count: 32))
        let issued = book.issueApproved(for: key, deviceID: "phone")
        #expect(issued.expiresAt == clock.now.addingTimeInterval(120))
        #expect(book.approval(of: issued.secret, key: key, deviceID: "phone") == .approved)
        #expect(book.approval(of: issued.secret, key: other, deviceID: "phone") == .approvedForAnother)
        #expect(book.approval(of: issued.secret, key: key, deviceID: "tablet") == .approvedForAnother)
        #expect(book.approval(of: book.issue().secret, key: key, deviceID: "phone") == .none)
        // The ordinary calls never see or spend an approved secret.
        #expect(!book.isOutstanding(issued.secret))
        #expect(!book.redeem(issued.secret))
        #expect(!book.redeemApproved(issued.secret, key: other, deviceID: "phone"))
        #expect(!book.redeemApproved(issued.secret, key: key, deviceID: "tablet"))
        #expect(book.redeemApproved(issued.secret, key: key, deviceID: "phone"))
        #expect(!book.redeemApproved(issued.secret, key: key, deviceID: "phone"))
        #expect(book.approval(of: issued.secret, key: key, deviceID: "phone") == .none)
        // An ordinary secret is not an approved one.
        let ordinary = book.issue().secret
        #expect(!book.redeemApproved(ordinary, key: key, deviceID: "phone"))
        #expect(book.isOutstanding(ordinary))
        let late = book.issueApproved(for: key, deviceID: "phone")
        clock.now = clock.now.addingTimeInterval(120)
        #expect(!book.redeemApproved(late.secret, key: key, deviceID: "phone"))
    }

    @Test func inviteBookReportsAnOutstandingSecretWithoutSpendingIt() {
        let clock = Clock()
        let book = RunnerInviteBook(now: { clock.now })
        let issued = book.issue(lifetime: 3600)
        #expect(book.isOutstanding(issued.secret))
        #expect(book.isOutstanding(issued.secret))
        #expect(!book.isOutstanding(Data(repeating: 0, count: 32)))
        #expect(book.redeem(issued.secret))
        #expect(!book.isOutstanding(issued.secret))
        let later = book.issue(lifetime: 3600)
        clock.now = clock.now.addingTimeInterval(3601)
        #expect(!book.isOutstanding(later.secret))
    }

    @Test("@spec REMOTE-34.1: The pairing verification code shall be six digits derived from the host key, the device key, the invite secret and the device nonce.")
    func verificationCodeDependsOnEveryInput() throws {
        let host = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32))
        let device = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 2, count: 32))
        let other = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 3, count: 32))
        let secret = Data(repeating: 4, count: 32), nonce = Data(repeating: 5, count: 16)
        let code = PairingVerificationCode.invite(hostKey: host, deviceKey: device, secret: secret, nonce: nonce)
        #expect(code.count == 6)
        #expect(code.allSatisfy { $0.isNumber })
        #expect(code == PairingVerificationCode.invite(hostKey: host, deviceKey: device, secret: secret, nonce: nonce))
        let variants = [
            PairingVerificationCode.invite(hostKey: other, deviceKey: device, secret: secret, nonce: nonce),
            PairingVerificationCode.invite(hostKey: host, deviceKey: other, secret: secret, nonce: nonce),
            PairingVerificationCode.invite(hostKey: host, deviceKey: device, secret: Data(repeating: 6, count: 32), nonce: nonce),
            PairingVerificationCode.invite(hostKey: host, deviceKey: device, secret: secret, nonce: Data(repeating: 7, count: 16)),
        ]
        // Four independent six-digit values colliding with the original is not a realistic outcome.
        #expect(variants.contains { $0 != code })
        #expect(Set(variants + [code]).count >= 4)
        #expect(PairingVerificationCode.display("471926") == "47 19 26")
    }

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }
}
