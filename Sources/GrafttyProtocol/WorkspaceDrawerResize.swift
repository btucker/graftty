/// Transient drawer height shown during a drag. The workspace saves its
/// returned height when the divider ends the gesture.
public struct WorkspaceDrawerResize {
    private var startHeight: Double?
    public private(set) var previewHeight: Double?

    public init() {}

    public mutating func update(translation: Double, savedHeight: Double, available: Double) {
        let start = startHeight ?? WorkspaceLayout<String>.clampedDrawerHeight(savedHeight, available: available)
        startHeight = start
        previewHeight = WorkspaceLayout<String>.clampedDrawerHeight(start - translation, available: available)
    }

    public mutating func end() -> Double? {
        defer {
            startHeight = nil
            previewHeight = nil
        }
        return previewHeight
    }
}
