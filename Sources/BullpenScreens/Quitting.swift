import AppKit
import BullpenCore
import BullpenProtocol

/// A question before something is gone, or news with something to do about it. It stands on its own, because the menu of the
/// app also works without a window.
struct Question: Equatable {
    var title: String
    var detail: String
    /// `nil` if there is only something to read.
    var yes: String?
    var no: String
    /// Whether nothing is lost with a yes, so that Return means it.
    var isSafe = false

    /// What a look for new versions has found.
    /// - Parameter problem: Why the look failed. What is known from before is no answer to it.
    init(_ words: UpdateWords, problem: String? = nil) {
        // Everything but "there is nothing newer" goes on in Settings, if there is something to do.
        let isNews = words.isGood != true && !words.actions.isEmpty && words.actions != [.look]
        // Commands stand where they can be copied.
        let detail = Reading.sentence(words.withoutCommand ?? words.detail)
        self.init(
            noUpdateCheck: problem.map { Reading.sentence($0) + (isNews ? " \(words.title)." : "") } ?? "")
        if problem == nil { (title, self.detail) = (words.title, detail) }
        if isNews { (yes, no) = ("Show in Settings", "Close") }
    }
    init(noUpdateCheck why: String) {
        (title, detail, no, isSafe) = ("Bullpen couldn't check for updates", why, "OK", true)
    }

    init(cancelling job: String, _ loss: String) {
        (title, detail, yes, no) = ("Cancel \(job)?", loss, "Cancel Job", "Keep Job")
    }
    init(fillingInFrom job: String) {
        title = "Replace what's filled in under New render?"
        detail =
            "You've made changes there that aren't in the queue yet. The settings of \(job) would replace them."
        (yes, no) = ("Replace", "Keep My Changes")
    }
    static let clearingForm = Question(
        title: "Clear the form?", detail: "You've made changes that aren't in the queue yet.",
        yes: "Clear the Form", no: "Keep My Changes")
    private init(title: String, detail: String, yes: String, no: String) {
        (self.title, self.detail, self.yes, self.no) = (title, detail, yes, no)
    }
    private static let stays =
        "from Live, Frames, the history and search. Your rendered frames aren't deleted, and Bullpen still uses the render times for its estimates. This can't be undone."
    init(removing job: String) {
        title = "Remove \(job) from the history?"
        (detail, yes, no) = ("It disappears \(Self.stays)", "Remove Job", "Keep Job")
    }
    init(removing count: Int, olderThan days: Int?) {
        let jobs = Words.count(count, "job")
        title = "Remove \(jobs) from the history?"
        let which =
            days.map { "This includes every job that ended more than \($0) days ago" }
            ?? "This includes every job that has ended"
        detail = "\(which), no matter which filters are on. They disappear \(Self.stays)"
        (yes, no) = ("Remove \(Words.count(count, "Job"))", count == 1 ? "Keep Job" : "Keep Jobs")
    }

    /// In their order, the one for Return first.
    var buttons: [String] { isSafe ? [yes, no].compactMap(\.self) : [no, yes].compactMap(\.self) }

    var meansYes: NSApplication.ModalResponse? {
        yes.flatMap(buttons.firstIndex).map {
            .init(NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + $0)
        }
    }
    @MainActor var alert: NSAlert {
        let alert = NSAlert()
        (alert.messageText, alert.informativeText) = (title, detail)
        for button in buttons {
            alert.addButton(withTitle: button).hasDestructiveAction = button == yes && !isSafe
        }
        return alert
    }

    @MainActor static func ask(_ question: Question) async -> Bool {
        await withCheckedContinuation { answer in
            // From the run loop and not from this task, which would keep every other one waiting: the queue, the menu bar
            // item and notifications go on while the question is open.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let alert = question.alert
                    let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                        guard event.keyCode == 53 else { return event }
                        NSApplication.shared.stopModal(withCode: .cancel)
                        return nil
                    }
                    NSApplication.shared.activate()
                    // Whatever else ends it is a no.
                    let isYes = alert.runModal() == question.meansYes
                    if let escape { NSEvent.removeMonitor(escape) }
                    answer.resume(returning: isYes)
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
        guard queue.isExporting || queue.setup.isBusy else { return .terminateNow }
        guard !queue.isExporting || asking() else { return .terminateCancel }
        // What waits can end now. An install takes seconds, and halfway the queue would have no service.
        queue.setup.cancel()
        // It may have ended while somebody was reading the question.
        Task {
            await queue.setup.wait()
            await queue.cancelExports()
            done()
        }
        return .terminateLater
    }

    private static func isSure() -> Bool {
        let alert = NSAlert()
        alert.messageText = "A video is still exporting"
        alert.informativeText = "If you quit now, the export is cancelled. Jobs in the queue keep running."
        alert.addButton(withTitle: "Keep Exporting")
        alert.addButton(withTitle: "Cancel Export and Quit")
        NSApplication.shared.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
}
