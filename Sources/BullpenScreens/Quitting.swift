import AppKit

/// The question before a job is cancelled that would lose something. It stands on its own, because the menu of the app
/// also works without a window.
@MainActor enum Cancelling {
    static func isSure(_ question: String, _ loss: String) async -> Bool {
        await withCheckedContinuation { answer in
            // From the run loop and not from this task, which would keep every other one waiting: the queue, the menu bar
            // item and notifications go on while the question is open.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let alert = NSAlert()
                    alert.messageText = question
                    alert.informativeText = loss
                    alert.addButton(withTitle: "Keep Job")
                    alert.addButton(withTitle: "Cancel Job").hasDestructiveAction = true
                    // Return keeps the job already, and a button has only one key.
                    let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                        guard event.keyCode == 53 else { return event }
                        NSApplication.shared.stopModal(withCode: .alertFirstButtonReturn)
                        return nil
                    }
                    NSApplication.shared.activate()
                    let isSure = alert.runModal() == .alertSecondButtonReturn
                    if let escape { NSEvent.removeMonitor(escape) }
                    answer.resume(returning: isSure)
                }
            }
        }
    }
}

/// Jobs go on without the app, because the service runs them. A video that this app exports would end with it.
@MainActor public enum Quitting {
    /// Asks only if something would be lost, and doesn't leave half a video behind.
    public static func answer(for queue: Queue) -> NSApplication.TerminateReply {
        answer(for: queue, asking: isSure) { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
    }

    static func answer(for queue: Queue, asking: () -> Bool, done: @escaping @MainActor () -> Void)
        -> NSApplication.TerminateReply
    {
        guard queue.isExporting else { return .terminateNow }
        guard asking() else { return .terminateCancel }
        // It may have ended while somebody was reading the question.
        Task {
            await queue.cancelExports()
            done()
        }
        return .terminateLater
    }

    private static func isSure() -> Bool {
        let alert = NSAlert()
        alert.messageText = "A video is still exporting"
        alert.informativeText = "Quitting cancels the export. Jobs in the queue keep running."
        alert.addButton(withTitle: "Keep Exporting")
        alert.addButton(withTitle: "Cancel Export and Quit")
        NSApplication.shared.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
}
