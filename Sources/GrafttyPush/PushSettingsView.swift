import SwiftUI

public struct PushSettingsView: View {
    @ObservedObject private var service: PushService
    private let requestPermission: (() async -> Void)?
    private let signOut: (() async -> Void)?

    public init(service: PushService, requestPermission: (() async -> Void)? = nil,
                signOut: (() async -> Void)? = nil) {
        self.service = service
        self.requestPermission = requestPermission
        self.signOut = signOut
    }
    public var body: some View {
        Section {
            if !service.isSignedIn {
                Text("""
                    To get an alert on your iPhone or iPad when an agent on your Mac needs attention, \
                    sign in with the same GitHub account on both devices. \
                    Your Mac encrypts the alert text so only the paired device receiving it can read it. \
                    You can pair devices and use terminals without signing in.
                    """)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Notification relay URL", text: $service.serviceURL)
                .disabled(service.isSignedIn || service.isBusy)
                .autocorrectionDisabled()
            if service.isSignedIn {
                if let requestPermission {
                    Button("Allow notifications") { Task { await requestPermission() } }
                }
                Button("Sign out of notifications", role: .destructive) {
                    Task {
                        if let signOut { await signOut() }
                        else { await service.signOut() }
                    }
                }
            } else {
                Button("Sign in with GitHub") {
                    Task {
                        await service.signIn()
                        if service.isSignedIn { await requestPermission?() }
                    }
                }
            }
            Text(service.status).font(.caption).foregroundStyle(.secondary)
        } header: { Text("Attention notifications") }
        .disabled(service.isBusy)
    }
}
