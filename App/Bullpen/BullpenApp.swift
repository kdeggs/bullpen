import AppKit
import BullpenScreens
import SwiftUI

/// The Mac app. Everything it shows comes from the background service, through the same socket the command uses.
@main
struct BullpenApp: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    @State private var queue: Queue
    @State private var notifications: Notifications?
    @Environment(\.openWindow) private var openWindow

    init() {
        let queue = Queue(Line())
        _queue = State(initialValue: queue)
        Delegate.queue = queue
        // After an update, this app still belongs to the version before.
        queue.onReplaced = { Reopening.now() }
        // For as long as the app runs, so that the menu bar item and notifications work without a window.
        Task { await queue.follow() }
    }

    var body: some Scene {
        // One queue, so one window.
        Window("Bullpen", id: "main") {
            MainWindow(queue: queue).onAppear { listen() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1360, height: 880)
        .commands { QueueCommands(queue: queue) { open() } }

        MenuBarExtra {
            MenuPanel(queue: queue) { open() }
        } label: {
            // Also there when the app starts without its window.
            MenuLabel(queue: queue).onAppear { listen() }
        }
        .menuBarExtraStyle(.window)
    }

    private func listen() {
        if notifications == nil { notifications = Notifications(queue) { open() } }
    }

    private func open() {
        openWindow(id: "main")
        NSApplication.shared.activate()
    }
}

/// Without a window, the menu bar item and the notifications go on.
@MainActor private final class Delegate: NSObject, NSApplicationDelegate {
    static weak var queue: Queue?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.queue.map(Quitting.answer) ?? .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
