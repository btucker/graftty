import GrafttyWatchKit
import SwiftUI

@main
struct GrafttyWatchApp: App {
    @State private var connection = WatchPhoneConnection()

    var body: some Scene {
        WindowGroup {
            WatchInboxView(connection: connection)
                .task { connection.activate() }
        }
        .backgroundTask(.watchConnectivity) { await connection.receiveBackgroundUpdate() }
    }
}
