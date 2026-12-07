#if canImport(UIKit)
import GrafttyProtocol
import GrafttyPush
import GrafttyPushReceiver
import GrafttyRemoteClient
import UIKit
import UserNotifications

@MainActor
enum MobilePushNotifications {
    static let service = PushService(kind: .phone) { UIDevice.current.name }

    private static let registration = PushRegistration(
        requestToken: { UIApplication.shared.registerForRemoteNotifications() },
        stopRegistration: { UIApplication.shared.unregisterForRemoteNotifications() },
        updateRelay: { token in
            guard let token else {
                try await service.updatePhone(token: nil)
                return
            }
            guard let identity = try ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory).load() else {
                throw PushRelayError.invalidResponse
            }
            let key = try SharedPushKeychain().loadOrCreatePublicKey()
            try await service.updatePhone(token: token.hex) { enabledAt in
                try PushRecipientKey(publicKey: key, signingKey: identity, enabledAt: enabledAt).rawRepresentation
            }
        },
        onError: { _ in
            service.report("Could not confirm notification registration. Graftty retries when this app becomes active.")
        }
    )

    static func pinnedHosts() throws -> [PushTrustedHost] {
        try PinnedHostStore(directory: PinnedHostStore.defaultDirectory).list().map {
            PushTrustedHost(deviceID: $0.id, publicKey: $0.publicKey.rawRepresentation)
        }
    }

    static func refresh() async {
        guard service.isSignedIn else {
            await registration.updateAuthorization(allowed: false, enrolled: false)
            return
        }
        let allowed = await canReceiveAlerts()
        guard !Task.isCancelled, service.isSignedIn else { return }
        do {
            try SharedPushKeychain().saveTrustedHosts(allowed ? pinnedHosts() : [])
        } catch {
            service.report("Could not update paired hosts for notifications.")
            if allowed { return }
        }
        await registration.updateAuthorization(allowed: allowed, enrolled: true)
    }

    static func requestPermission() async {
        await MobileAgentNotifications.shared.requestAuthorization()
        await refresh()
    }

    static func signOut() async {
        await service.signOut {
            if let keys = try? SharedPushKeychain() {
                try? keys.saveTrustedHosts([])
                try? keys.removePrivateKey()
            }
        }
        await refresh()
    }

    static func receiveDeviceToken(_ token: Data) async {
        guard service.isSignedIn, await canReceiveAlerts() else {
            await refresh()
            return
        }
        await registration.receiveToken(token)
    }

    private static func canReceiveAlerts() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
    }

    static func open(_ userInfo: [AnyHashable: Any]) -> RemoteNotificationEvent? {
        guard service.isSignedIn,
              let keys = try? SharedPushKeychain(), let key = try? keys.privateKey(),
              let hosts = try? pinnedHosts() else { return nil }
        return try? PushNotificationReceiver.open(userInfo, privateKey: key, hosts: hosts)
    }


}

@MainActor
public final class MobilePushNotificationDelegate: NSObject, UIApplicationDelegate {
    public func application(_ application: UIApplication,
                            didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await MobilePushNotifications.receiveDeviceToken(deviceToken) }
    }

    public func application(_ application: UIApplication,
                            didFailToRegisterForRemoteNotificationsWithError error: Error) {
        if MobilePushNotifications.service.isSignedIn {
            MobilePushNotifications.service.report("Apple could not register this device for notifications.")
        }
    }
}
#endif
