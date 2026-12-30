import AppKit
import BullpenCore
import BullpenProtocol

/// A question before something is gone. It stands on its own, because the menu of the app also works without a window.
struct Question: Equatable {
    var title: String
    var detail: String
    var yes: String
    var no: String

    init(cancelling job: String, _ loss: String) {
        (title, detail, yes, no) = ("Cancel \(job)?", loss, "Cancel Job", "Keep Job")
    }
    private static let stays =
        "from Live, Frames, the history and the search. Rendered frames stay where they are, and Bullpen still uses the render times for estimates. This can't be undone."
    init(removing job: String) {
        title = "Remove \(job) from the history?"
        (detail, yes, no) = ("It disappears \(Self.stays)", "Remove Job", "Keep Job")
    }
    init(removing count: Int, olderThan days: Int?) {
        let jobs = Words.count(count, "job")
        title = "Remove \(jobs) from the history?"
        let which = days.map { "They ended more than \($0) days ago" } ?? "These are all jobs that have ended"
        detail = "\(which), whatever the filters show. They disappear \(Self.stays)"
        (yes, no) = ("Remove \(Words.count(count, "Job"))", count == 1 ? "Keep Job" : "Keep Jobs")
    }

    @MainActor static func ask(_ question: Question) async -> Bool {
        await withCheckedContinuation { answer in
            // From the run loop and not from this task, which would keep every other one waiting: the queue, the menu bar
            // item and notifications go on while the question is open.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let alert = NSAlert()
                    alert.messageText = question.title
                    alert.informativeText = question.detail
                    alert.addButton(withTitle: question.no)
                    alert.addButton(withTitle: question.yes).hasDestructiveAction = true
                    // Return changes nothing already, and a button has only one key.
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
