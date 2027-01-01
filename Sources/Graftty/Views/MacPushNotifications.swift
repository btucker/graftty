import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyPush

@MainActor
enum MacPushNotifications {
    static let service = PushService(kind: .mac, displayName: AppServices.localHostDisplayName)
    private static let peers = TrustedPeerStore(directory: TrustedPeerStore.defaultDirectory)

    static func publish(repo: RepoEntry, worktree: WorktreeEntry, kind: RemoteNotificationEvent.Kind,
                        paneSlotID: String?, timestamp: Date, title: String, body: String,
                        isCurrent: @escaping @MainActor @Sendable () -> Bool) {
        publish(isCurrent: isCurrent) { origin, fingerprint in
            let projectID = "\(origin.deviceID.value):\(repo.id.uuidString)"
            let worktreeID = SidebarHostNavigation.worktreeID(for: worktree, projectID: projectID)
            return RemoteNotificationEvent(
                id: PushNotificationIdentity.eventID(originDeviceID: origin.deviceID, worktreeID: worktreeID,
                    paneID: paneSlotID, kind: kind, timestamp: timestamp),
                kind: kind, origin: origin,
                originFingerprint: fingerprint, worktreeID: worktreeID, paneID: paneSlotID,
                title: AgentTextPreview.prefix(worktree.brief?.title ?? title, bytes: 160),
                body: AgentTextPreview.prefix(body, bytes: 480), timestamp: timestamp)
        }
    }

    static func publish(_ card: HostApprovalCard, isCurrent: @escaping @MainActor @Sendable () -> Bool) {
        publish(isCurrent: isCurrent) { origin, fingerprint in
            RemoteNotificationEvent(
                id: card.id, kind: .hostApproval, origin: origin, originFingerprint: fingerprint,
                // Every event needs one. It also groups these alerts on the phone.
                worktreeID: RemoteNotificationEvent.Kind.hostApproval.rawValue, paneID: nil,
                title: AgentTextPreview.prefix(card.title, bytes: 160),
                body: AgentTextPreview.prefix(card.reason, bytes: 480), timestamp: Date())
        }
    }

    private static func publish(isCurrent: @escaping @MainActor @Sendable () -> Bool,
                                event makeEvent: (WorktreeOrigin, RemoteIdentityFingerprint) -> RemoteNotificationEvent) {
        guard service.isSignedIn else { return }
        do {
            guard let key = try HostIdentityStore(directory: HostIdentityStore.defaultDirectory).load() else { return }
            let origin = WorktreeOrigin(deviceID: try AppServices.localRemoteDeviceID(),
                                        deviceLabel: String(AppServices.localHostDisplayName().prefix(64)), relayDepth: 0)
            let fingerprint = RemoteIdentityFingerprint(of: try .init(rawRepresentation: key.publicKey.rawRepresentation))
            let event = makeEvent(origin, fingerprint)
            let kind = event.kind
            let paired = try mobileKeys(for: kind)
            Task {
                await service.publish(event, signingKey: key, pairedKeys: paired, isCurrent: {
                    isCurrent() && paired.isSubset(of: (try? mobileKeys(for: kind)) ?? [])
                })
            }
        } catch {
            service.report("Could not read the Mac’s pairing identity for notifications.")
        }
    }

    private static func mobileKeys(for kind: RemoteNotificationEvent.Kind) throws -> Set<Data> {
        recipientKeys(in: try peers.list(), for: kind)
    }

    static func recipientKeys(in peers: [TrustedPeer], for kind: RemoteNotificationEvent.Kind) -> Set<Data> {
        Set(peers.filter { peer in
            kind == .hostApproval ? peer.canAnswerApprovals : peer.kind == .iphone || peer.kind == .ipad
        }.map(\.publicKey.rawRepresentation))
    }
}
