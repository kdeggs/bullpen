import AppKit
import BullpenCore
import BullpenProtocol
import Foundation
import SwiftUI
import Testing

@testable import BullpenScreens

@Suite("New versions in the app") @MainActor
struct UpdatesTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let newest = UpdateReport.Release(
        version: "1.1.0",
        changes: [
            "Compare two versions of a frame with a wipe", "EXR frames open about twice as fast",
            "Fixed: a paused job could lose its place in line",
        ], page: "https://github.com/kdeggs/bullpen/releases/tag/v1.1.0")
    static func report(
        _ version: String = "1.0.0", source: Bool = false, looks: Bool = true, looked: Date? = now,
        problem: String? = nil, newest: UpdateReport.Release? = newest,
        at progress: UpdateReport.Progress? = nil,
        blocked: String? = nil
    ) -> UpdateReport {
        UpdateReport(
            version: version, isBuiltFromSource: source, looksDaily: looks, lookedAt: looked,
            problem: problem,
            newest: newest, progress: progress, blocked: blocked)
    }
    static func progress(
        _ state: UpdateReport.Progress.State, waitsFor: [String] = [], reason: String? = nil,
        paused: [String] = []
    ) -> UpdateReport.Progress {
        .init(state, "1.1.0", from: "1.0.0", at: now, waitsFor: waitsFor, reason: reason, paused: paused)
    }
    static let render = pretendJob(12, "Opening shot", .rendering) { $0.framesTotal = 240 }
    /// Every state, with a name for its picture.
    static let states: [(name: String, report: UpdateReport)] = [
        ("off", report(looks: false, looked: nil, newest: nil)), ("newest", report(newest: nil)),
        ("available", report()),
        ("downloading", report(at: progress(.downloading))),
        (
            "waiting",
            report(at: progress(.waiting, waitsFor: ["Opening shot to finish its frame", "Export to end"]))
        ),
        ("installing", report(at: progress(.installing))),
        ("updated", report("1.1.0", newest: nil, at: progress(.updated, paused: ["Opening shot"]))),
        ("undone", report(at: progress(.undone, reason: "It didn't answer"))),
        ("failed", report(at: progress(.failed, reason: "The download size doesn't match. Try again"))),
        (
            "blocked",
            report(
                blocked:
                    "Bullpen is in a folder this account can't change. Move it to the Applications folder in your home folder, or ask whoever manages this Mac."
            )
        ), ("source", report(source: true)),
        (
            "offline",
            report(
                problem: "GitHub can't be reached: The internet connection appears to be offline", newest: nil
            )
        ),
    ]

    @Test("Every state says what is true, and offers only what can be done")
    func words() {
        func words(_ name: String) -> UpdateWords {
            UpdateWords(
                Self.states.first { $0.name == name }!.report, rendering: [Self.render], now: Self.now)
        }
        let off = words("off")
        #expect(
            off.detail == "Bullpen hasn't checked for updates yet." && off.actions == [.look]
                && off.hasSwitch)
        #expect(words("newest").title == "Version 1.0.0 is the newest" && words("newest").isGood == true)
        let new = words("available")
        #expect(new.title == "Version 1.1.0 is available" && new.changes.count == 3)
        #expect(new.actions == [.install("1.1.0"), .notes(Self.newest.page)] && !new.hasSwitch)
        #expect(new.note == "Opening shot pauses after the current frame and resumes after the update.")
        #expect(words("downloading").actions == [.cancel])
        #expect(
            words("waiting").detail
                == "Waiting for Opening shot to finish its frame and Export to end. No new jobs start until the update is done, but your scripts keep running."
        )
        #expect(words("installing").actions.isEmpty, "from here on it goes to its end")
        let done = words("updated")
        #expect(
            done.title == "Updated to version 1.1.0"
                && done.detail.hasSuffix("Opening shot resumes on its own."))
        #expect(words("undone").title == "Version 1.1.0 didn't start")
        #expect(
            words("undone").actions == [.tryAgain("1.1.0"), .look, .log, .report] && words("undone").hasSwitch
        )
        #expect(words("failed").detail == "The download size doesn't match. Try again.")
        #expect(
            words("blocked").actions == [.showApp, .notes(Self.newest.page)], "it can't be installed here")
        #expect(words("source").command == "git pull && make install\nbullpen service install")
        #expect(!words("source").actions.contains(.install("1.1.0")))
        #expect(words("offline").isGood == false && words("offline").actions == [.look])
    }

    /// What the menu would ask about each state.
    private static func question(_ name: String, problem: String? = nil) -> Question {
        var report = states.first { $0.name == name }!.report
        report.problem = problem ?? report.problem
        return Question(UpdateWords(report, now: now), problem: report.isBusy ? nil : report.problem)
    }

    @Test("What the menu found is said in full, and leads to Settings only if there is something to do")
    func questions() {
        #expect(Self.question("newest").title == "Version 1.0.0 is the newest")
        for name in ["newest", "updated", "installing", "offline"] {
            #expect(Self.question(name).buttons == ["OK"], "\(name)")
        }
        for name in ["available", "source", "blocked", "undone", "failed", "waiting", "downloading"] {
            let question = Self.question(name)
            #expect(question.buttons == ["Show in Settings", "Close"], "\(name): Return goes on")
            #expect(question.detail.hasSuffix("."), "\(name)")
        }
        #expect(Self.question("available").detail == "You have version 1.0.0.")
        // A command can't be copied from there.
        #expect(
            Self.question("source").detail
                == "You have version 1.0.0. The command to update it is in Settings.")
        #expect(
            UpdateWords(menu: Self.report(source: true), now: Self.now)?.detail
                == "You have version 1.0.0. The command to update it is in Settings.",
            "two sentences, two periods")
    }

    @Test("A look that failed never seems to have worked, whatever was known before")
    func failedLook() {
        for name in ["newest", "available", "source", "blocked", "undone", "failed", "updated", "offline"] {
            let question = Self.question(name, problem: "GitHub can't be reached")
            #expect(question.title == "Bullpen couldn't check for updates", "\(name)")
            #expect(question.detail.hasPrefix("GitHub can't be reached."), "\(name)")
        }
        #expect(
            Self.question("available", problem: "GitHub can't be reached").detail
                == "GitHub can't be reached. Version 1.1.0 is available.")
        let words = UpdateWords(
            Self.report(problem: "GitHub can't be reached"), rendering: [Self.render], now: Self.now)
        #expect(words.note?.hasPrefix("GitHub can't be reached. Opening shot pauses") == true)
        #expect(Self.question("installing", problem: "GitHub can't be reached").title.hasPrefix("Installing"))
    }

    @Test("The menu looks once at a time, and Settings then shows the box for updates")
    func checking() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        var questions: [Question] = []
        queue.confirms = {
            questions.append($0)
            return $0.yes != nil
        }
        service.state.withLock {
            ($0.updates, $0.delays[UpdatesAsk.name]) = (Self.report(newest: nil), .milliseconds(300))
        }
        async let first = queue.checkForUpdates()
        async let second = queue.checkForUpdates()
        let went = await [first, second]
        #expect(went == [false, false] && questions.count == 1 && queue.screen == .live)
        #expect(service.state.withLock { $0.changes } == ["look for updates"])
        service.state.withLock { ($0.updates, $0.delays) = (Self.report(), [:]) }
        queue.problem = "Job 12 can't be moved"
        #expect(await queue.checkForUpdates() && queue.screen == .settings && queue.showsUpdates)
        #expect(queue.problem == "Job 12 can't be moved", "that is about something else")
    }

    @Test("Why the menu couldn't look stands in its answer, and what is on screen stays there")
    func refusedLook() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        var questions: [Question] = []
        queue.confirms = {
            questions.append($0)
            return false
        }
        queue.problem = "Job 12 can't be moved"
        service.state.withLock { $0.refusal = Problem(.notPossibleNow, "Try again later") }
        #expect(await !queue.checkForUpdates())
        #expect(questions.last == Question(noUpdateCheck: "Try again later."))
        service.state.withLock { ($0.refusal, $0.unreachable) = (nil, .notRunning) }
        #expect(await !queue.checkForUpdates())
        #expect(questions.last == Question(noUpdateCheck: "The Bullpen service can't be reached."))
        #expect(queue.problem == "Job 12 can't be moved")
        // It is only gone because it is being replaced.
        service.state.withLock {
            ($0.unreachable, $0.updates) = (nil, Self.report(at: Self.progress(.installing)))
        }
        _ = await queue.checkForUpdates()
        service.state.withLock { $0.unreachable = .notRunning }
        _ = await queue.checkForUpdates()
        #expect(
            questions.last?.detail == "Version 1.1.0 is being installed. Check again in a moment.")
    }

    @Test("Settings scrolls to the box for updates once")
    func scrolling() async throws {
        let queue = Queue(try busyQueue())
        await queue.look()
        let view = NSHostingView(rootView: SettingsScreen(queue: queue))
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 1200, height: 420), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        func scrolled() -> CGFloat? {
            func find(_ view: NSView) -> NSScrollView? {
                view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first
            }
            return find(view)?.contentView.bounds.minY
        }
        let before = try #require(scrolled())
        queue.showsUpdates = true
        for _ in 0..<40 where scrolled() == before {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(try #require(scrolled()) > before + 50 && !queue.showsUpdates)
    }

    @Test("Before something is lost, Return keeps it, and the button that loses it is red")
    func questionButtons() {
        let cancel = Question(cancelling: "Shot", "")
        #expect(cancel.buttons == ["Keep Job", "Cancel Job"] && cancel.meansYes == .alertSecondButtonReturn)
        #expect(cancel.alert.buttons.map(\.hasDestructiveAction) == [false, true])
        #expect(Question(removing: 3, olderThan: 30).buttons == ["Keep Jobs", "Remove 3 Jobs"])
        let update = Self.question("available")
        #expect(update.meansYes == .alertFirstButtonReturn)
        #expect(update.alert.buttons.map(\.hasDestructiveAction) == [false, false])
        #expect(Self.question("newest").meansYes == nil, "there is nothing to say yes to")
    }

    @Test("What is over is over: a day later, or once there is something newer")
    func later() {
        let done = Self.report("1.1.0", newest: nil, at: Self.progress(.updated))
        let next = UpdateWords(done, now: Self.now + 90_000)
        #expect(next.title == "Version 1.1.0 is the newest")
        var newer = Self.newest
        newer.version = "1.2.0"
        let undone = Self.report(newest: newer, at: Self.progress(.undone))
        #expect(UpdateWords(undone, now: Self.now).title == "Version 1.2.0 is available")
        // This window is still the old one, and only opening the right copy helps.
        let old = UpdateWords(done, canReopen: true, now: Self.now)
        #expect(old.actions == [.reopen] && old.detail == "Reopen Bullpen to use the new version.")
        #expect(UpdateWords(done, canReopen: true, isExporting: true, now: Self.now).actions.isEmpty)
        #expect(!UpdateWords(done, now: Self.now).actions.contains(.reopen))
        let resumed = Self.report("1.1.0", newest: nil, at: Self.progress(.updated, paused: ["Opening shot"]))
        #expect(!UpdateWords(resumed, now: Self.now + 3600).detail.contains("resumes"), "that is long over")
        // Taken back, or repaired: what failed isn't offered for ever.
        #expect(
            UpdateWords(Self.report(newest: nil, at: Self.progress(.undone)), now: Self.now).actions == [
                .look
            ])
    }

    @Test("After the app was moved, it says how to connect it again")
    func moved() {
        var report = Self.report()
        report.movedFrom = "/Volumes/Work/Bullpen.app/"
        let words = UpdateWords(report, setup: .idle, own: "1.0.0", now: Self.now)
        #expect(words.actions == [.connect] && words.title == "The Bullpen app was moved")
        #expect(UpdateWords(report, own: "1.0.0", now: Self.now).detail.hasSuffix("Move it back there."))
        let old = UpdateWords(report, setup: .idle, own: "0.9.0", now: Self.now)
        #expect(!old.actions.contains(.connect) && old.detail.hasSuffix("Replace it with version 1.0.0."))
        let menu = UpdateWords(menu: report, setup: .idle, own: "1.0.0", now: Self.now)
        #expect(
            menu?.detail.hasPrefix("The service was installed from") == true && menu?.actions == [.connect])
        let waiting = UpdateWords(
            report, setup: .waiting(["Opening shot to finish its frame"]), own: "1.0.0", now: Self.now)
        #expect(
            waiting.detail
                == "Waiting for Opening shot to finish its frame. No new jobs start until then."
                && waiting.actions == [.stopConnecting])
        let failed = UpdateWords(report, setup: .failed("The drive is full"), own: "1.0.0", now: Self.now)
        #expect(failed.note == "The drive is full." && failed.actions == [.connect])
        report = Self.report()
        report.appVersion = "1.1.0"
        #expect(UpdateWords(report, setup: .idle, now: Self.now).actions == [.connect])
        let replaced = UpdateWords(report, now: Self.now)
        #expect(replaced.title == "The app is version 1.1.0, and the service is still 1.0.0")
        #expect(replaced.command == "bullpen service install" && replaced.actions.count == 1)
        // Also after an update that failed, because that is why somebody would do it by hand.
        report.progress = Self.progress(.failed)
        #expect(UpdateWords(report, now: Self.now) == replaced)
        let short = UpdateWords(menu: report, now: Self.now)
        #expect(
            short?.detail == "The command to bring them together is in Settings"
                && short?.actions.isEmpty == true)
        report.appVersion = "0.9.0"
        let older = UpdateWords(report, setup: .idle, now: Self.now)
        #expect(older.command == nil && !older.actions.contains(.connect), "it can't read the queue")
    }

    @Test("Only what has frames left pauses and resumes")
    func pausing() throws {
        func note(_ jobs: JobReport...) -> String? {
            UpdateWords(Self.report(), rendering: jobs, now: Self.now).note
        }
        func detail(_ jobs: JobReport...) -> String? {
            UpdateWords(menu: Self.report(), rendering: jobs, now: Self.now)?.detail
        }
        let whole = try pretendJob(1, "Export", .rendering) { $0.framesTotal = nil }
        let still = try pretendJob(2, "Still", .rendering) { ($0.framesTotal, $0.framesDone) = (1, 0) }
        let last = try pretendJob(3, "Last one", .rendering) { ($0.framesTotal, $0.framesDone) = (9, 8) }
        let other = try pretendJob(4, "Closing shot", .rendering) { ($0.framesTotal, $0.framesDone) = (9, 3) }
        #expect(note(whole) == nil && note(still) == nil && note(last) == nil && note() == nil)
        #expect(
            note(whole, Self.render, other)
                == "Opening shot and Closing shot pause after the current frame and resume after the update.")
        #expect(detail(whole) == "Installs as soon as nothing would be interrupted")
        #expect(detail() == "Ready to install")
        #expect(detail(Self.render) == "Installs after the current frame")
        #expect(detail(Self.render, whole) == "Installs as soon as nothing would be interrupted")
        #expect(Reading.sentence("server..") == "server." && Reading.sentence("a") == "a.")
    }

    @Test("The menu bar only speaks up when there is something to do or to wait for")
    func menu() {
        func menu(_ name: String) -> UpdateWords? {
            UpdateWords(
                menu: Self.states.first { $0.name == name }!.report, rendering: [Self.render], now: Self.now)
        }
        for quiet in ["off", "newest", "updated", "offline"] { #expect(menu(quiet) == nil, "\(quiet)") }
        #expect(menu("available")?.detail == "Installs after the current frame")
        #expect(menu("available")?.changes.isEmpty == true)
        #expect(menu("waiting")?.detail == "Waiting for Opening shot to finish its frame and Export to end")
        #expect(menu("waiting")?.actions == [.cancel])
    }

    @Test("The buttons do what they say, and the switch asks nobody before it is on")
    func buttons() async {
        let service = PretendService()
        service.state.withLock { $0.updates = Self.report(looks: false, looked: nil, newest: nil) }
        let queue = Queue(service)
        await queue.look()
        #expect(queue.updates?.looksDaily == false && service.state.withLock { $0.changes }.isEmpty)
        await queue.looksForUpdates(true)
        await queue.lookForUpdates()
        service.state.withLock { $0.updates = Self.report() }
        await queue.install(update: "1.1.0")
        #expect(queue.updates?.progress?.state == .downloading && queue.isUpdating)
        // The service is gone for a moment, and what is on screen says why.
        service.state.withLock { $0.unreachable = .notRunning }
        // However long the frame before it took.
        queue.updateOnRecord = { .init(.installing, "1.1.0", from: "1.0.0", at: Date() - 4000) }
        await queue.look()
        #expect(queue.connection == .notRunning && queue.isUpdating)
        #expect(queue.coming == "1.1.0")
        // An app that never heard of the update from the service finds it in the files, too.
        let new = Queue(service)
        new.updateOnRecord = queue.updateOnRecord
        await new.look()
        #expect(new.isUpdating && new.coming == "1.1.0")
        queue.updateOnRecord = { nil }
        await queue.look()
        #expect(!queue.isUpdating, "nobody is at it any more, so the service is really gone")
        await queue.look()
        #expect(queue.connection == .notRunning, "the app goes on without it")
        service.state.withLock { $0.unreachable = nil }
        await queue.cancelUpdate()
        #expect(!queue.isUpdating && !queue.isInUse)
        queue.search = "o"
        #expect(queue.isInUse, "what somebody has typed isn't thrown away")
        #expect(
            service.state.withLock { $0.changes } == [
                "look-for-updates on", "look for updates", "install 1.1.0", "cancel update",
            ])
    }

    @Test("An agent's request shows what would happen, and the buttons name the versions")
    func request() {
        let request = ChangeRequest(
            id: 4, state: .open, kind: .update, job: .noJob, name: "Bullpen 1.1.0", version: "1.1.0",
            requestedBy: "Codex", why: "The new version can compare two frames", at: Self.now)
        var render = Self.render
        render.framesDone = 97
        let status = StatusAsk.Answer(rendering: [render], line: [], ended: [])
        #expect(
            Consequences(request, in: status).steps.map(\.title) == [
                "Opening shot pauses after the current frame", "Bullpen starts version 1.1.0",
                "Opening shot resumes",
            ])
        #expect(Consequences(request, in: status).steps.first?.detail == "All 97 finished frames are kept.")
        #expect(
            Wording.allows(request) == "Install 1.1.0"
                && Wording.declines(request) == "Keep \(Bullpen.version)")
        var old = status
        old.requests = []
        var new = status
        new.requests = [request]
        let news = News.between((old, Self.now), new)
        #expect(news.map(\.title) == ["Install Bullpen 1.1.0?"] && news.first?.request == request)
    }

    @Test("The app opens again only if the new version stands in its place")
    func reopening() throws {
        let app = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)/Bullpen.app")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: app.appending(path: "Contents"), withIntermediateDirectories: true)
        func put(_ version: String) throws {
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleShortVersionString": version], format: .xml, options: 0
            ).write(to: app.appending(path: "Contents/Info.plist"))
        }
        try put("1.0.0")
        #expect(!Reopening.isDue(for: "1.1.0", app: app, own: "1.0.0"), "this copy wasn't replaced")
        try put("1.1.0")
        #expect(Reopening.isDue(for: "1.1.0", app: app, own: "1.0.0"))
        #expect(!Reopening.isDue(for: "1.1.0", app: app, own: "1.1.0"))
    }
}
