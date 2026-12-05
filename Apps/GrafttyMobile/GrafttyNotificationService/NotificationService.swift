import Foundation
import GrafttyPushReceiver
import GrafttyProtocol
import UserNotifications

/// Decrypt only after the phone's first unlock. On timeout or failed
/// authentication, show generic text. The app can authenticate the sealed route on tap.
final class NotificationService: UNNotificationServiceExtension {
    private let stateLock = NSLock()
    private var completion: ((UNNotificationContent) -> Void)?
    private var fallback: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        content.title = "Graftty"
        content.subtitle = ""
        content.body = "Open Graftty to check agent activity."
        stateLock.lock()
        completion = contentHandler
        fallback = content
        stateLock.unlock()
        do {
            let keys = try SharedPushKeychain()
            let event = try PushNotificationReceiver.open(request.content.userInfo,
                privateKey: keys.privateKey(), hosts: keys.trustedHosts())
            guard let authenticated = content.mutableCopy() as? UNMutableNotificationContent else {
                finish(content)
                return
            }
            authenticated.title = event.title
            authenticated.body = event.body
            authenticated.threadIdentifier = event.origin.deviceID.value + ":" + event.worktreeID
            finish(authenticated)
        } catch {
            finish(content)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        stateLock.lock()
        let content = fallback
        stateLock.unlock()
        if let content { finish(content) }
    }

    private func finish(_ content: UNNotificationContent) {
        stateLock.lock()
        let handler = completion
        completion = nil
        stateLock.unlock()
        handler?(content)
    }
}
