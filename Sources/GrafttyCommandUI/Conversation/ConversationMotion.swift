import SwiftUI

/// Every duration in the conversation, in seconds. Something that is still
/// there moves to its new place, and only what is new appears.
public enum ConversationMotion {
    public static let move = 0.2
    public static let draw = 0.17
    public static let drawDelay = 0.07
    #if os(macOS)
    public static let fadeIn = 0.14
    #else
    public static let fadeIn = 0.12
    #endif
    public static let fadeInDelay = 0.08
    public static let fadeOut = 0.08
    public static let arrow = 0.15
    public static let markHold = 1.5
    public static let markFade = 0.2
    /// A longer jump starts this far from its end.
    public static let longJump: CGFloat = 400

    /// Nil removes the movement. Use it for anything that moves or draws itself.
    public static func animation(_ seconds: Double, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: seconds)
    }
}
