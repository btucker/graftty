import Foundation
import Testing
@testable import GrafttyPush

@MainActor
struct PushRegistrationTests {
    @Test("@spec NOTIF-1.32: When mobile push authorization changes or Apple issues a new token, the application shall synchronize the latest authorized token, ignore late callbacks after authorization is withdrawn, and disable its relay registration.")
    func authorizationAndTokenRotation() async {
        var actions: [String] = []
        let registration = PushRegistration(
            requestToken: { actions.append("register") },
            stopRegistration: { actions.append("unregister") },
            updateRelay: { actions.append($0?.hex ?? "disable") }
        )

        await registration.updateAuthorization(allowed: false, enrolled: false)
        #expect(actions.isEmpty)
        await registration.updateAuthorization(allowed: true, enrolled: true)
        await registration.receiveToken(Data([0x01, 0x02]))
        await registration.receiveToken(Data([0x01, 0x02]))
        await registration.receiveToken(Data([0x03]))
        await registration.updateAuthorization(allowed: false, enrolled: true)
        await registration.receiveToken(Data([0x04]))
        #expect(actions == ["register", "0102", "03", "unregister", "disable"])

        await registration.updateAuthorization(allowed: true, enrolled: true)
        await registration.receiveToken(Data([0x05]))
        await registration.updateAuthorization(allowed: true, enrolled: false)
        await registration.receiveToken(Data([0x06]))
        #expect(actions.suffix(3) == ["register", "05", "unregister"])
    }
}
