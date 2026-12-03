import CryptoKit
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Testing
@testable import Graftty

@Suite("Devices settings pane")
struct DevicesSettingsPaneTests {
    @Test("@spec REMOTE-33.49: When the user asks for an invite before the Tailcat host is listening or after it failed to start, the application shall copy nothing and show the reason.")
    func inviteNotReadyOrFailed() {
        var copied: [String] = []
        let spy: (String) -> Void = { copied.append($0) }
        #expect(DevicesSettingsPane.copyInvite({ nil }, copy: spy) == .notReady)
        #expect(DevicesSettingsPane.copyInvite({ throw TailcatMacHost.StartupFailure(message: "no device ID") }, copy: spy) == .failed("no device ID"))
        #expect(copied.isEmpty)
        #expect(DevicesSettingsPane.copyInvite({ "graftty-invite-1:abc" }, copy: spy) == .copied("graftty-invite-1:abc"))
        #expect(copied == ["graftty-invite-1:abc"])
    }

    @Test("@spec REMOTE-33.52: While an invite was just copied, the Devices pane shall show Copied on the Copy Invite button for 3 seconds.")
    func copiedLabelLastsThreeSecondsFromTheLatestCopy() {
        #expect(DevicesSettingsPane.CopiedLabel.duration == .seconds(3))
        var label = DevicesSettingsPane.CopiedLabel()
        #expect(!label.isShown)
        let first = label.show()
        let second = label.show()
        // The first copy's timer ends while the second copy's 3 seconds still run.
        label.expire(first)
        #expect(label.isShown)
        label.expire(second)
        #expect(!label.isShown)
    }

    @Test("@spec REMOTE-33.50: When the user removes a saved Mac, the confirmation shall say its terminals close here and that the other Mac still trusts this Mac until removed there.")
    func macConfirmation() {
        let c = SavedHostsSection.removalConfirmation(label: "Studio Mac", kind: .mac)
        #expect(c.title == "Remove Studio Mac?")
        #expect(c.message == "Its terminals close on this Mac. Studio Mac still trusts this Mac until you remove this Mac under Settings → Devices there.")
    }

    @Test("@spec REMOTE-33.51: When the user removes a saved Linux runner, the confirmation shall say the runner keeps this Mac's key and that Update Runner is lost even if the runner is added again.")
    func runnerConfirmation() {
        let c = SavedHostsSection.removalConfirmation(label: "build", kind: .linuxRunner)
        #expect(c.title == "Remove build?")
        #expect(c.message.contains("The runner keeps this Mac's key"))
        #expect(c.message.contains("does not bring Update Runner… back"))
    }

    @Test func kindFollowsTheLinuxPin() throws {
        let key = try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        let id = RemoteDeviceID(value: "build")
        let remote = RemoteMac(id: id, label: "build", fingerprint: RemoteIdentityFingerprint(of: key))
        let linuxPin = PinnedHost(
            id: id, kind: .linux, publicKey: key, displayName: "build",
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_000),
            pairingURL: URL(string: "http://build.local:9000")!)
        #expect(SavedHostsSection.kind(of: remote, trustedLinuxHosts: [id: linuxPin]) == .linuxRunner)
        #expect(SavedHostsSection.kind(of: remote, trustedLinuxHosts: [:]) == .mac)
    }

    @Test("@spec REMOTE-33.56: If removing a saved host fails, then the Devices pane shall keep that host's row and show the error for that host until its removal is retried or succeeds.")
    func removalErrorsAreKeptPerHost() {
        let a = RemoteMacIdentity(id: RemoteDeviceID(value: "a"), fingerprint: fingerprint(1))
        let b = RemoteMacIdentity(id: RemoteDeviceID(value: "b"), fingerprint: fingerprint(2))
        var errors = SavedHostsSection.RemovalErrors()
        errors.fail(a, "Could not remove: boom")
        errors.fail(b, "Could not remove: boom")
        // Identical text from two hosts stays two distinct entries.
        #expect(errors.entries.map(\.id) == [a, b])
        #expect(errors.entries.map(\.message) == ["Could not remove: boom", "Could not remove: boom"])
        errors.retry(b)
        #expect(errors.entries.map(\.id) == [a])
        errors.retry(a)
        #expect(errors.entries.isEmpty)
    }

    private func fingerprint(_ byte: UInt8) -> RemoteIdentityFingerprint {
        try! RemoteIdentityFingerprint(rawBytes: Data(repeating: byte, count: 32))
    }

    @Test("@spec REMOTE-34.9: While a pairing request is waiting, the Devices pane shall show the requesting device's name and its verification code with Accept and Decline.")
    @MainActor func pairingRequestSheetCopy() throws {
        let request = PairingRequest(
            id: UUID(), deviceID: RemoteDeviceID(value: "phone"), displayName: "Ben's iPhone", kind: .iphone,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 2, count: 32)),
            origin: .invite, code: "471926")
        let copy = PairingRequestSheet.copy(for: request)
        #expect(copy.title == "\u{201C}Ben's iPhone\u{201D} wants to connect to this Mac")
        #expect(copy.prompt == "Check that it shows the same code:")
        #expect(copy.code == "47 19 26")
        #expect(copy.detail.contains("invite"))
    }

    @Test("@spec REMOTE-34.15: When a pairing request carries a long, multi-line or blank device name, the Devices pane shall show the name as one short line, or as an unnamed device.")
    @MainActor func pairingRequestSheetFlattensTheDeviceName() throws {
        func title(_ name: String) throws -> String {
            PairingRequestSheet.copy(for: PairingRequest(
                id: UUID(), deviceID: RemoteDeviceID(value: "phone"), displayName: name, kind: .iphone,
                publicKey: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 2, count: 32)),
                origin: .invite, code: "471926")).title
        }
        // The requesting device chooses its own name, so it cannot be trusted to be a name.
        let hostile = try title("Phone\n\nAccept to finish\tthe update.\u{0007}" + String(repeating: "x", count: 500))
        #expect(!hostile.contains(where: { $0.isNewline || $0 == "\t" || $0 == "\u{0007}" }))
        #expect(hostile.hasPrefix("\u{201C}Phone Accept to finish the update."))
        #expect(hostile.hasSuffix("\u{2026}\u{201D} wants to connect to this Mac"))
        #expect(hostile.count <= 80)
        // One character can carry any number of combining marks, which draw over the lines around it.
        let stacked = try title("a" + String(repeating: "\u{0301}", count: 5000))
        #expect(stacked.unicodeScalars.count <= 250)
        #expect(stacked.hasSuffix("\u{2026}\u{201D} wants to connect to this Mac"))
        #expect(try title(" \n\t ") == "A device wants to connect to this Mac")
        #expect(try title("Ben's iPhone") == "\u{201C}Ben's iPhone\u{201D} wants to connect to this Mac")
    }

    @Test("@spec REMOTE-35.16: The Devices pane shall say whether this Mac is visible to nearby devices, and when it is not it shall say why and offer the action that restores it.")
    @MainActor func acceptanceStatusRow() {
        typealias Status = DevicesSettingsPane.AcceptanceStatus
        func status(visible: Bool = true, paused: Bool = false, nearby: NearbyPairingGate.State = .visible,
                    denied: Bool = false) -> Status {
            Status.make(isVisible: visible, isPausedForIdle: paused, nearby: nearby, localNetworkDenied: denied)
        }
        let on = status()
        #expect(on.text == "Visible to nearby devices while this pane is open")
        #expect(on.isOn)
        #expect(on.action == .none)
        #expect(on.detail == nil)

        let paused = status(visible: false, paused: true, nearby: .off)
        #expect(paused.text == "Not visible to nearby devices")
        #expect(paused.action == .makeVisible)
        #expect(!paused.isOn)

        let struckOut = status(nearby: .turnedOff)
        #expect(struckOut.text == "Nearby pairing turned off after three requests that were not accepted")
        #expect(struckOut.action == .makeVisible)
        #expect(!struckOut.isOn)
        // A pasted invite is still accepted in these states, and the row says so.
        #expect(struckOut.detail == Status.inviteStillWorks)

        let denied = status(denied: true)
        #expect(denied.text == "Nearby pairing needs Local Network access")
        #expect(denied.action == .openLocalNetworkSettings)
        #expect(denied.detail == Status.inviteStillWorks)
        #expect(!denied.isOn)

        let starting = status(nearby: .starting)
        #expect(starting.text == "Starting…")
        #expect(starting.action == .none)
        #expect(!starting.isOn)

        // Screen locked or pane out of view: nothing to click.
        let hidden = status(visible: false, nearby: .off)
        #expect(hidden.text == "Not accepting new devices right now")
        #expect(hidden.action == .none)
        // Three strikes outrank a refused permission: Make Visible is the action that helps first.
        #expect(status(nearby: .turnedOff, denied: true).action == .makeVisible)
    }

    @Test @MainActor func aWindowCountsAsOnScreenOnlyWhenItCanBeSeen() {
        #expect(PairingVisibilityObserver.isOnScreen(isVisible: true, isMiniaturized: false, occluded: false))
        #expect(!PairingVisibilityObserver.isOnScreen(isVisible: false, isMiniaturized: false, occluded: false))
        #expect(!PairingVisibilityObserver.isOnScreen(isVisible: true, isMiniaturized: true, occluded: false))
        #expect(!PairingVisibilityObserver.isOnScreen(isVisible: true, isMiniaturized: false, occluded: true))
        // Another Settings tab, a detached view or a hidden one is not the Devices pane in view.
        #expect(PairingVisibilityObserver.isPaneShown(isSelected: true, inWindow: true, isHidden: false))
        #expect(!PairingVisibilityObserver.isPaneShown(isSelected: false, inWindow: true, isHidden: false))
        #expect(!PairingVisibilityObserver.isPaneShown(isSelected: true, inWindow: false, isHidden: false))
        #expect(!PairingVisibilityObserver.isPaneShown(isSelected: true, inWindow: true, isHidden: true))
        #expect(PairingVisibilityObserver.screenIsLocked(session: nil))
        #expect(PairingVisibilityObserver.screenIsLocked(session: ["CGSSessionScreenIsLocked": true]))
        #expect(!PairingVisibilityObserver.screenIsLocked(session: [:]))
    }
}
