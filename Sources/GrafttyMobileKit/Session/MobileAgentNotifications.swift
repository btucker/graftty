#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import Observation
import UserNotifications
import os

struct MobileApprovalNotificationRoute: Equatable {
    let hostID: UUID
    let cardID: UUID
    let originDeviceID: RemoteDeviceID
    let originFingerprint: RemoteIdentityFingerprint?
}

@MainActor @Observable
final class MobileAgentNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MobileAgentNotifications()
    private enum Pending {
        case route(MobileStopNotificationRoute)
        case push(RemoteNotificationEvent)
        case approval(MobileApprovalNotificationRoute)
    }

    private var pending: Pending?
    var pendingRoute: MobileStopNotificationRoute? {
        if case .route(let route) = pending { route } else { nil }
    }
    var pendingPush: RemoteNotificationEvent? {
        if case .push(let event) = pending { event } else { nil }
    }
    var pendingApproval: MobileApprovalNotificationRoute? {
        if case .approval(let route) = pending { route } else { nil }
    }
    private var center: UNUserNotificationCenter?
    private let defaults: UserDefaults
    private let prepareRequest: (UNNotificationRequest) -> UNNotificationRequest
    /// Replaces the system permission prompt in tests.
    private let askSystem: (@MainActor () async throws -> Void)?
    private var ledger: MobileStopNotificationLedger
    private var authorizationRequested = false
    // Observes submission without replacing the native notification service.
    var didSubmitRequest: ((UNNotificationRequest) -> Void)?
    // Observes only decoded, native default-action responses; never supplies a route.
    var didReceiveResponse: ((String, MobileStopNotificationRoute) -> Void)?
    // Observes the OS presentation callback without changing its options.
    var didReceivePresentationRequest: ((String, UInt) -> Void)?
    private static let storageKey = "GrafttyMobile.stopNotifications"
    private static let logger = Logger(subsystem: "dev.graftty.mobile", category: "Notifications")

    override convenience init() { self.init(defaults: .standard) }

    init(defaults: UserDefaults,
         prepareRequest: @escaping (UNNotificationRequest) -> UNNotificationRequest = { $0 },
         askSystem: (@MainActor () async throws -> Void)? = nil) {
        self.defaults = defaults
        self.askSystem = askSystem
        self.prepareRequest = prepareRequest
        ledger = defaults.data(forKey: Self.storageKey).flatMap {
            try? JSONDecoder().decode(MobileStopNotificationLedger.self, from: $0)
        } ?? .init()
        super.init()
    }

    /// Called by the application entry point before launch completes. Keeping
    /// system access here lets views and standalone tests construct state safely.
    func install() {
        guard center == nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        self.center = center
    }

    func requestAuthorization() async {
        guard center != nil || askSystem != nil, !authorizationRequested else { return }
        authorizationRequested = true
        do {
            if let askSystem { try await askSystem() }
            else { _ = try await center?.requestAuthorization(options: [.alert, .sound]) }
        }
        catch { Self.logger.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)") }
    }

    func receive(_ rows: [WorktreePanes], hostID: UUID) async {
        guard let center else { return }
        let previous = ledger
        let notifications = ledger.receive(rows, hostID: hostID)
        if ledger != previous { defaults.set(try? JSONEncoder().encode(ledger), forKey: Self.storageKey) }
        guard !notifications.isEmpty else { return }
        let hasPushOrigins = notifications.contains { $0.pushDelivery != nil }
        let scope = hasPushOrigins ? await MobilePushNotifications.service.phoneDeliveryScope() : nil
        let pinnedIDs = scope == nil ? Set<RemoteDeviceID>()
            : Set(((try? MobilePushNotifications.pinnedHosts()) ?? []).map(\.deviceID))
        for notification in notifications {
            if notification.selectsPush(for: scope, pinnedHosts: pinnedIDs) { continue }
            do {
                let request = prepareRequest(Self.request(for: notification))
                try await center.add(request)
                didSubmitRequest?(request)
            } catch {
                Self.logger.error("Stop notification submission failed")
            }
        }
    }

    static func request(for notification: MobileStopNotification) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.subtitle = notification.subtitle
        content.body = notification.body
        content.sound = .default
        if let route = try? JSONEncoder().encode(notification.route) {
            content.userInfo = ["kind": "mobile_agent_stop", "route": route.base64EncodedString()]
        }
        return UNNotificationRequest(identifier: notification.identifier, content: content, trigger: nil)
    }

    func consume(_ route: MobileStopNotificationRoute) {
        if pendingRoute == route { pending = nil }
    }

    func consume(_ route: MobileApprovalNotificationRoute) {
        if pendingApproval == route { pending = nil }
    }

    func restorePush(_ event: RemoteNotificationEvent, hostID: UUID?) {
        guard pendingPush == event else { return }
        pending = nil
        guard let hostID else { return }
        if event.kind == .hostApproval {
            pending = .approval(.init(hostID: hostID, cardID: event.id, originDeviceID: event.origin.deviceID,
                                      originFingerprint: event.originFingerprint))
            return
        }
        pending = .route(.init(hostID: hostID, worktreePath: "", worktreeID: event.worktreeID,
            originDeviceID: event.origin.deviceID, paneID: nil, paneSlotID: event.paneID,
            originFingerprint: event.originFingerprint))
    }

    /// Routes a tapped notification. RootView opens it once the app is unlocked.
    func open(_ request: UNNotificationRequest) {
        if request.content.userInfo["kind"] as? String == "mobile_agent_stop",
           let encoded = request.content.userInfo["route"] as? String,
           let data = Data(base64Encoded: encoded),
           let route = try? JSONDecoder().decode(MobileStopNotificationRoute.self, from: data) {
            pending = .route(route)
            didReceiveResponse?(request.identifier, route)
        } else if let event = MobilePushNotifications.open(request.content.userInfo) {
            openPush(event)
        }
    }

    func openPush(_ tapped: RemoteNotificationEvent) {
        pending = .push(tapped)
    }

    func discardPendingPush() {
        if pendingRoute == nil { pending = nil }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let request = notification.request
        let isLocal = request.content.userInfo["kind"] as? String == "mobile_agent_stop"
        Task { @MainActor in
            let visible = isLocal || MobilePushNotifications.open(request.content.userInfo) != nil
            let options: UNNotificationPresentationOptions = visible ? [.banner, .sound] : []
            didReceivePresentationRequest?(request.identifier, options.rawValue)
            completionHandler(options)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            completionHandler()
            return
        }
        let request = response.notification.request
        Task { @MainActor in
            defer { completionHandler() }
            open(request)
        }
    }
}
#endif
