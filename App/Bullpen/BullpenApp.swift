import BullpenScreens
import SwiftUI

/// The Mac app. Everything it shows comes from the background service, through the same socket the command uses.
@main
struct BullpenApp: App {
    @State private var queue = Queue(Line())

    var body: some Scene {
        // One queue, so one window.
        Window("Bullpen", id: "main") { MainWindow(queue: queue) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1360, height: 880)
            .commands { QueueCommands(queue: queue) }
    }
}
