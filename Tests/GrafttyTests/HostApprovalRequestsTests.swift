import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("Host approval requests")
struct HostApprovalRequestsTests {
    @MainActor private final class Clock { var now = ContinuousClock.now }

    private let clock = Clock()
    private let requests: HostApprovalRequests

    init() {
        let clock = clock
        requests = HostApprovalRequests(now: { clock.now })
        requests.hasApprovers = { true }
    }

    private func requester(_ name: String = "a", worktree: UUID = UUID()) -> HostApprovalRequests.Requester {
        .init(key: .init(worktree: worktree, request: .addProject(path: name), target: nil), source: "app / fix")
    }

    private func ask(_ requester: HostApprovalRequests.Requester?, timeout: Duration = .seconds(30), isActive: Bool = true,
                     askHere: @escaping @MainActor () async -> SocketApprovalPrompt.Decision) async -> SocketApprovalPrompt.Decision {
        await requests.decision(for: .init(reason: "Launch"), from: requester, timeout: timeout,
                                isActive: { isActive }, askHere: askHere)
    }

    @Test("@spec ATTN-2.49: If the Mac cannot show or finish its own approval prompt, such as while it is locked, then it shall keep waiting for a paired phone until the prompt would have expired.")
    func lockedMacStillWaitsForThePhone() async throws {
        let request = requester()
        async let decision = ask(request) { .unanswered }
        while requests.cards.first?.commandIsWaiting != true { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        let openCard = try #require(requests.cards.first?.id)
        #expect(requests.answer(openCard, with: .remember))
        #expect(await decision == .remember)
    }

    @Test func cardOutlivesTheCommandUntilItsOriginalDeadline() async throws {
        let request = requester()
        var announced = 0
        requests.announce = { _ in announced += 1 }
        #expect(await ask(request, timeout: .milliseconds(10)) { .unanswered } == .unanswered)
        let card = try #require(requests.cards.first)
        #expect(!card.commandIsWaiting)

        clock.now += .seconds(14 * 60)
        #expect(await ask(request, timeout: .milliseconds(10)) { .unanswered } == .unanswered)
        #expect(requests.cards.map(\.id) == [card.id])
        #expect(announced == 1)

        clock.now += .seconds(60)
        #expect(!requests.answer(card.id, with: .once))
        #expect(requests.isEmpty)
        #expect(requests.revision == nil)
    }

    @Test func lateApprovalIsTakenOnceBeforeItExpires() throws {
        let request = requester()
        for waits in [Duration.seconds(60), .seconds(15 * 60)] {
            requests.park(.init(reason: "Launch"), from: request)
            let openCard = try #require(requests.cards.first?.id)
            #expect(requests.answer(openCard, with: .once))
            #expect(requests.takeLateApproval(for: requester().key) == nil)
            clock.now += waits
            #expect(requests.takeLateApproval(for: request.key) == (waits < HostApprovalRequests.lifetime ? .once : nil))
            #expect(requests.takeLateApproval(for: request.key) == nil)
        }
    }

    @Test func denyingClosesTheCard() throws {
        let request = requester()
        requests.park(.init(reason: "Launch"), from: request)
        let id = try #require(requests.cards.first?.id)
        #expect(requests.respond(to: .answer(id: id, decision: .deny)) == .hostApprovals([]))
        #expect(requests.takeLateApproval(for: request.key) == nil)
        guard case .error(HostApprovalRequest.goneCode, _, _, _) = requests.respond(to: .answer(id: id, decision: .once)) else {
            Issue.record("Accepted a second answer")
            return
        }
    }

    @Test("@spec ATTN-2.50: If Graftty cannot verify the worktree behind a request, then the request shall not stay open to paired phones after its command stops waiting.")
    func unverifiedRequestLeavesNoCard() async {
        #expect(await ask(nil, timeout: .milliseconds(10)) { .unanswered } == .unanswered)
        #expect(requests.isEmpty)
    }

    @Test func macRefusalClosesTheCard() async {
        #expect(await ask(requester()) { .deny } == .deny)
        #expect(requests.isEmpty)
    }

    @Test func phoneCannotAnswerAfterTheMacDid() async throws {
        var phoneAccepted: Bool?
        let decision = await ask(requester()) { [requests] in
            let id = requests.cards[0].id
            Task { phoneAccepted = requests.answer(id, with: .once) }
            return .deny
        }
        while phoneAccepted == nil { await Task.yield() }
        #expect(decision == .deny)
        #expect(phoneAccepted == false)
    }

    @Test(arguments: [true, false])
    func phoneAnswersWhileTheExpiredPromptCloses(isVerified: Bool) async throws {
        var accepted: Bool?
        let decision = await ask(isVerified ? requester() : nil, timeout: .milliseconds(10)) { [requests] in
            let id = requests.cards[0].id
            try? await Task.sleep(for: .seconds(30))
            accepted = requests.answer(id, with: .once)
            return .unanswered
        }
        #expect(accepted == isVerified)
        #expect(decision == (isVerified ? .once : .unanswered))
        #expect(requests.isEmpty)
    }

    @Test func rememberIsHonoredOnlyWhereItWasOffered() throws {
        #expect(SocketApprovalPrompt.Decision(.remember, offersRemember: false) == .once)
        #expect(SocketApprovalPrompt.Decision(.remember, offersRemember: true) == .remember)
        #expect(!SocketApprovalPrompt.compute(host: "a", fingerprint: "b", origin: "c").offersRemember)
    }

    @Test("@spec ATTN-2.51: When ten requests are open to paired phones, the Mac shall keep further requests on its own prompt only.")
    func openCardsAreLimited() async {
        for index in 0..<12 { requests.park(.init(reason: "Launch"), from: requester("\(index)")) }
        #expect(requests.cards.count == 10)
        #expect(await ask(requester("more")) { .once } == .once)
        #expect(requests.cards.count == 10)
    }

    @Test("@spec ATTN-2.52: When the user forgets approvals, the Mac shall close requests left open to paired phones and discard late approvals.")
    func forgettingClearsLateApprovals() throws {
        let approvals = RemoteSocketApprovals(defaults: nil)
        approvals.requests.hasApprovers = { true }
        let approved = requester("approved")
        approvals.requests.park(.init(reason: "Launch"), from: approved)
        let openCard = try #require(approvals.requests.cards.first?.id)
        #expect(approvals.requests.answer(openCard, with: .once))
        approvals.requests.park(.init(reason: "Launch"), from: requester("open"))
        approvals.forgetAll()
        #expect(approvals.requests.isEmpty)
        #expect(approvals.requests.takeLateApproval(for: approved.key) == nil)
    }

    @Test func withoutAPairedPhoneOnlyTheMacAnswers() async {
        requests.hasApprovers = { false }
        #expect(await ask(requester(), timeout: .milliseconds(1)) { .once } == .once)
        requests.park(.init(reason: "Launch"), from: requester())
        #expect(requests.isEmpty)
    }

    @Test("@spec ATTN-2.53: The Mac shall show, announce and accept approvals only for an iPhone or iPad whose current pairing key matches and which may control terminals and manage worktrees.")
    func onlyPairedPhonesMayAnswer() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TrustedPeerStore(directory: directory)
        var disabled = PairedDeviceCapabilities.defaultsAfterPairing
        disabled.worktreeManagement = .disabled
        let peers: [(RemoteDeviceKind, PairedDeviceCapabilities, Bool)] = [
            (.iphone, .defaultsAfterPairing, true), (.ipad, .defaultsAfterPairing, true),
            (.mac, .defaultsAfterPairing, false), (.linux, .defaultsAfterPairing, false), (.iphone, disabled, false),
        ]
        for (index, (kind, capabilities, allowed)) in peers.enumerated() {
            let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: UInt8(index + 1), count: 32))
            let peer = TrustedPeer(id: .init(value: "peer-\(index)"), kind: kind, publicKey: key, displayName: "Peer",
                                   capabilities: capabilities, pairedAt: Date(), lastSeenAt: nil)
            try store.add(peer)
            PairedHostRequest.$identity.withValue(.init(deviceID: peer.id, fingerprint: peer.fingerprint)) {
                #expect(PairedHostRequest.canAnswerApprovals(in: store) == allowed)
            }
            let otherKey = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 99, count: 32))
            PairedHostRequest.$identity.withValue(.init(deviceID: peer.id, fingerprint: otherKey)) {
                #expect(!PairedHostRequest.canAnswerApprovals(in: store))
            }
        }
        #expect(!PairedHostRequest.canAnswerApprovals(in: store))
        let stored = try store.list()
        let notified = MacPushNotifications.recipientKeys(in: stored, for: .hostApproval)
        #expect(notified == Set(stored.filter(\.canAnswerApprovals).map(\.publicKey.rawRepresentation)))
        #expect(notified.count == 2)
        #expect(MacPushNotifications.recipientKeys(in: stored, for: .agentStop).count == 3)
    }
}
