import SwiftUI

@MainActor private func runTrial(in install: (PlatformView) -> Void) {
    let arguments = CommandLine.arguments
    let isNative = arguments.contains("native")
    let split = arguments.contains("split")
    var list: TrialList = isNative ? NativeList() : SwiftUIList()
    if arguments.contains("tiled") { list = TiledList() }
    install(list.view)
    Task { @MainActor in
        try? await Task.sleep(for: .seconds(1))
        let harness = Harness(list: list, split: split)
        let results = arguments.contains("flick") ? await harness.watchFlicks() : arguments.contains("hard") ? await harness.runHard() : await harness.run()
        for result in results { print("RESULT \(arguments[1]) \(split ? "split" : "whole") " + String(data: try! JSONEncoder().encode(result), encoding: .utf8)!) }
        fflush(stdout)
        exit(0)
    }
}

#if os(macOS)
@main @MainActor final class TrialApp: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    static func main() {
        let app = NSApplication.shared
        let delegate = TrialApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.orderBack(nil)
        runTrial { view in view.frame = window.contentView!.bounds; view.autoresizingMask = [.width, .height]; window.contentView!.addSubview(view); window.layoutIfNeeded() }
    }
}
#else
@main final class TrialApp: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = TrialScene.self
        return configuration
    }
}

final class TrialScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        root.view.backgroundColor = .systemBackground
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        runTrial { view in
            view.frame = root.view.bounds.inset(by: UIEdgeInsets(top: 60, left: 0, bottom: 34, right: 0))
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            root.view.addSubview(view)
        }
    }
}
#endif
