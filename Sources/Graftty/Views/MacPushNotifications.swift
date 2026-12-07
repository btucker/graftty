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
        guard service.isSignedIn else { return }
        do {
            guard let key = try HostIdentityStore(directory: HostIdentityStore.defaultDirectory).load() else { return }
            let deviceID = try AppServices.localRemoteDeviceID()
            let name = AppServices.localHostDisplayName()
            let fingerprint = RemoteIdentityFingerprint(of: try .init(rawRepresentation: key.publicKey.rawRepresentation))
            let projectID = "\(deviceID.value):\(repo.id.uuidString)"
            let worktreeID = SidebarHostNavigation.worktreeID(for: worktree, projectID: projectID)
            let event = RemoteNotificationEvent(
                id: PushNotificationIdentity.eventID(originDeviceID: deviceID, worktreeID: worktreeID,
                    paneID: paneSlotID, kind: kind, timestamp: timestamp),
                kind: kind, origin: .init(deviceID: deviceID, deviceLabel: String(name.prefix(64)), relayDepth: 0),
                originFingerprint: fingerprint, worktreeID: worktreeID, paneID: paneSlotID,
                title: AgentTextPreview.prefix(worktree.brief?.title ?? title, bytes: 160),
                body: AgentTextPreview.prefix(body, bytes: 480), timestamp: timestamp)
            let paired = try mobileKeys()
            Task {
                await service.publish(event, signingKey: key, pairedKeys: paired, isCurrent: {
                    isCurrent() && paired.isSubset(of: (try? mobileKeys()) ?? [])
                })
            }
        } catch {
            service.report("Could not read the Mac’s pairing identity for notifications.")
        }
    }

    private static func mobileKeys() throws -> Set<Data> {
        Set(try peers.list().filter { $0.kind == .iphone || $0.kind == .ipad }.map(\.publicKey.rawRepresentation))
    }
}
