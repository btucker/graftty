import Foundation
import GrafttyProtocol
import Testing

struct PushDeliveryScopeTests {
    @Test("@spec NOTIF-1.33: When an enrolled mobile device receives an agent event through its authenticated connection, the application shall use a single system alert path for that occurrence and keep local alerts for events outside the active push enrollment.")
    func oneDeliveryPathPerOccurrence() {
        let mac = PushDeliveryScope(account: "test-account", enabledAt: Date(timeIntervalSinceReferenceDate: 10))
        let phone = PushDeliveryScope(account: "test-account", enabledAt: Date(timeIntervalSinceReferenceDate: 20))
        let other = PushDeliveryScope(account: "different-account", enabledAt: phone.enabledAt)
        let old = Date(timeIntervalSinceReferenceDate: 19)
        let current = Date(timeIntervalSinceReferenceDate: 20)
        #expect(mac.selectsPush(for: phone, occurredAt: current))
        #expect(!mac.selectsPush(for: nil, occurredAt: current))
        #expect(!mac.selectsPush(for: other, occurredAt: current))
        #expect(!mac.selectsPush(for: phone, occurredAt: old))
        #expect(!phone.selectsPush(for: mac, occurredAt: old))
    }
}
