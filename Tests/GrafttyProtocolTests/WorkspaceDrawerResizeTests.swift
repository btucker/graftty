import Testing
@testable import GrafttyProtocol

struct WorkspaceDrawerResizeTests {
    @Test("@spec LAYOUT-2.279: While a remote workspace drawer is being dragged, the application shall preview the height and save it to the workspace when the drag ends.")
    func drawerHeightIsCommittedOnce() {
        var layout = WorkspaceLayout<String>()
        var resize = WorkspaceDrawerResize()
        resize.update(translation: -80, savedHeight: layout.drawerHeight, available: 700)
        #expect(resize.previewHeight == 320)
        resize.update(translation: -110, savedHeight: layout.drawerHeight, available: 700)
        #expect(resize.previewHeight == 350)
        #expect(layout.drawerHeight == 240)
        if let height = resize.end() { layout.drawerHeight = height }
        #expect(layout.drawerHeight == 350)
        #expect(resize.previewHeight == nil)
        #expect(resize.end() == nil)
    }
}
