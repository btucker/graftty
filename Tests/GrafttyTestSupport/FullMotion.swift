#if os(macOS)
import AppKit

/// When the Mac reduces motion, SwiftUI turns transitions into fades, whatever the view's environment says.
/// For a test of movement, this process then sees that setting as off.
@MainActor public func withFullMotion<Value>(_ body: () async throws -> Value) async rethrows -> Value {
    guard let setting = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion)) else {
        preconditionFailure("NSWorkspace has no setting for reduced motion")
    }
    let off: @Sendable @convention(block) (NSWorkspace) -> Bool = { _ in false }
    let original = replaceSetting(with: imp_implementationWithBlock(off))
    defer { _ = replaceSetting(with: original) }
    return try await body()

    /// SwiftUI keeps the value that it read first until it hears of a change.
    func replaceSetting(with getter: IMP) -> IMP {
        defer { NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: NSWorkspace.shared) }
        return method_setImplementation(setting, getter)
    }
}
#endif
