import AppKit
import BullpenCore
import BullpenProtocol
import Foundation
import SwiftUI
import Testing

@testable import BullpenScreens

@Suite("What the app knows about the queue") @MainActor
struct QueueTests {
    @Test("It shows what renders, then what comes next, and keeps to the job somebody picked")
    func current() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        #expect(queue.connection == .connected && queue.current == JobID(12))
        #expect(queue.next?.job == JobID(13))
        #expect(queue.waiting.map(\.job) == [JobID(15)] && queue.approvals.map(\.job) == [JobID(14)])
        #expect(queue.senders.map(\.name) == ["Claude Code", "Codex"])

        queue.pick(JobID(15))
        await queue.look()
        #expect(queue.shown?.job == JobID(15))
        // Picking the one that renders means going along with whatever renders.
        queue.pick(JobID(12))
        #expect(queue.picked == nil)
        queue.pick(JobID(15))
        // Nobody knows the job any more, and then the app follows the render again.
        service.state.withLock { $0.status.line.removeAll { $0.job == JobID(15) } }
        await queue.look()
        await queue.look()
        #expect(queue.shown?.job == JobID(12))
        service.state.withLock { $0.status.rendering = [] }
        await queue.look()
        #expect(queue.current == JobID(13))
    }

    @Test("Going back to a job shows at once what was there, and another screen asks right away")
    func seen() async throws {
        let service = try busyQueue()
        let frame = FramesAsk.Frame(frame: 7, file: nil, seconds: 1, at: Date())
        service.state.withLock { $0.frames = [frame] }
        let queue = Queue(service)
        await queue.look()
        #expect(queue.settings.count > 0, "Settings has nothing to wait for")
        queue.screen = .frames
        await queue.look()
        let details = try #require(queue.shown?.details)
        #expect(queue.frames.all.count == 1)
        queue.pick(JobID(15))
        #expect(queue.frames.all.isEmpty && queue.shown?.job == JobID(15), "nothing of the other one")
        queue.pick(JobID(12))
        #expect(queue.frames.job == JobID(12) && queue.frames.all.count == 1)
        #expect(queue.shown?.details == details && !queue.frameTimes.isEmpty)

        var seen = Queue.Seen()
        for number in 1...20 { seen.keep(try pretendJob(number, "Shot", .finished) { _ in }, []) }
        #expect(seen.job(JobID(1)) == nil && seen.job(JobID(20)) != nil, "a night of jobs doesn't pile up")
    }

    @Test("Every job that hasn't ended can be cancelled, and only one at work asks first")
    func cancelling() async throws {
        func actions(_ state: JobReport.State, _ total: Int? = 9, _ reason: String? = nil) throws -> [String]
        {
            JobScreen.actions(
                for: try pretendJob(1, "Shot", state) { ($0.framesTotal, $0.reason) = (total, reason) }
            ).map(\.title)
        }
        for state in [JobReport.State.paused, .held] {
            #expect(try actions(state) == ["Resume", "Cancel job"])
        }
        #expect(try actions(.waiting) == ["Pause", "Cancel job"])
        #expect(try actions(.rendering) == ["Pause", "Stop after this frame"])
        #expect(try actions(.rendering, 9, "Pausing after this frame") == ["Keep rendering"])
        #expect(try actions(.rendering, nil) == ["Cancel job"], "a command has no frame to stop after")
        #expect(try actions(.finished).isEmpty && actions(.cancelled) == ["Resume"])
        let turn = try pretendJob(1, "Script", .cancelled) { $0.log = nil }
        #expect(JobScreen.actions(for: turn).isEmpty, "only its own terminal can start it again")
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        func cancelled() -> Int {
            service.state.withLock { state in state.changes.count { $0.contains("cancel") } }
        }
        var asked: [String] = []
        queue.confirms = { question in
            asked.append("\(question.title) \(question.detail)")
            return asked.count > 1
        }
        let atWork = try #require(queue.rendering.first)
        await queue.cancel(atWork)
        #expect(asked.count == 1 && cancelled() == 0, "kept")
        #expect(
            asked.first?.hasPrefix("Cancel Opening shot? You'll lose the frame that's rendering right now.")
                == true)
        // What the button still shows doesn't count.
        var old = atWork
        old.state = .waiting
        await queue.cancel(old)
        #expect(asked.count == 2 && cancelled() == 1)
        await queue.cancel(try #require(queue.waiting.first))
        #expect(asked.count == 2 && cancelled() == 2, "it has nothing to lose")
    }

    @Test("Only a job that goes on has no frames yet")
    func noFrames() throws {
        #expect(try Wording.noFrames(pretendJob(1, "Shot", .rendering)) == "No finished frames yet")
        #expect(try Wording.noFrames(pretendJob(1, "Shot", .failed)) == "No finished frames")
    }

    @Test("Before a job is cancelled, somebody hears what it would lose")
    func losses() throws {
        func loss(_ state: JobReport.State, _ change: (inout JobReport) -> Void = { _ in }) -> String? {
            Wording.lossOfCancelling(
                pretendJob(1, "Shot", state) {
                    ($0.framesTotal, $0.startedAt) = (9, Date())
                    change(&$0)
                })
        }
        for state in [JobReport.State.paused, .waiting, .held, .needsApproval, .pausedForJob, .cancelled] {
            #expect(loss(state) == nil)
        }
        #expect(loss(.rendering)?.contains("All finished frames are kept") == true)
        #expect(loss(.waiting) { $0.isAtWork = true }?.contains("lose the frame that's rendering") == true)
        for state in [JobReport.State.rendering, .waiting] {
            let piece = loss(state) { ($0.framesTotal, $0.isAtWork) = (nil, true) }
            #expect(piece == "This stops its program right away, and anything it hasn't saved is lost.")
        }
        for state in [JobReport.State.paused, .pausedForJob, .rendering] {
            #expect(
                loss(state) { $0.log = nil }?.contains("To run it again, start it yourself") == true
            )
        }
        #expect(loss(.waiting) { ($0.log, $0.startedAt) = (nil, nil) } == nil, "it hasn't begun")
    }

    @Test("A click on a frame time shows that frame, and the newest one comes back")
    func showFrame() async throws {
        let service = try busyQueue()
        let frames = [7, 8].map { FramesAsk.Frame(frame: $0, file: "/x/\($0).png", seconds: 1, at: Date()) }
        service.state.withLock { $0.frames = frames }
        let queue = Queue(service)
        await queue.look()
        await queue.show(frame: 7, of: JobID(12))
        #expect(queue.pickedOlderFrame?.frame == 7 && queue.pickedOlderFrame?.file == "/x/7.png")
        await queue.show(frame: 5, of: JobID(12))
        #expect(queue.pickedOlderFrame?.frame == 7, "nobody has that one")
        // Rendered again since the list was read.
        service.state.withLock { $0.frames[0].file = "/x/new.png" }
        await queue.show(frame: 7, of: JobID(12))
        #expect(queue.pickedOlderFrame?.file == "/x/new.png")
        queue.showNewestFrame()
        #expect(queue.pickedOlderFrame == nil && queue.picked == nil)
    }

    @Test("An answer that comes late doesn't take somebody back to a frame they have left")
    func lateFrame() async throws {
        let service = try busyQueue()
        service.state.withLock { state in
            state.frames = [7, 8].map { .init(frame: $0, file: "/x/\($0).png", seconds: 1, at: Date()) }
            state.delays[FramesAsk.name] = .milliseconds(200)
        }
        let queue = Queue(service)
        await queue.look()
        let late = Task { await queue.show(frame: 7, of: JobID(12)) }
        try await Task.sleep(for: .milliseconds(50))
        queue.showNewestFrame()
        await late.value
        #expect(queue.pickedOlderFrame == nil)
        let first = Task { await queue.show(frame: 7, of: JobID(12)) }
        try await Task.sleep(for: .milliseconds(50))
        await queue.show(frame: 8, of: JobID(12))
        await first.value
        #expect(queue.pickedOlderFrame?.frame == 8, "the last click counts")
    }

    @Test("What somebody chooses during a look is asked for right after it")
    func looksAgain() async throws {
        let service = try busyQueue()
        service.state.withLock { $0.delays[UpdatesAsk.name] = .milliseconds(300) }
        let queue = Queue(service)
        let following = Task { await queue.follow() }
        defer { following.cancel() }
        func looks() -> Int { service.state.withLock { state in state.asked.count { $0 == StatusAsk.name } } }
        for _ in 0..<200 where looks() == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(looks() == 1)
        queue.pick(JobID(11))
        // Without a window, the next regular look is 10 seconds away.
        for _ in 0..<300 where looks() < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(looks() == 2)
        try await Task.sleep(for: .seconds(1))
        #expect(looks() == 2, "once is enough")
    }

    @Test("Several marks go to the service at once, and a refusal takes back only what was new")
    func markSeveral() async throws {
        let service = try busyQueue()
        service.state.withLock { state in
            state.frames = (1...5).map { FramesAsk.Frame(frame: $0, file: nil, seconds: 1, at: Date()) }
            state.frames[1].isMarked = true
        }
        let queue = Queue(service)
        queue.screen = .frames
        await queue.look()
        service.state.withLock { $0.refusal = Problem(.badRequest, "No") }
        await queue.mark(FrameSet(1...3), true)
        #expect(queue.frames.marked == FrameSet([2]))
        service.state.withLock { $0.refusal = nil }
        await queue.mark(FrameSet(1...3), true)
        #expect(queue.frames.marked == FrameSet(1...3))
    }

    @Test("Only an agent's job takes a wish, and a job that renders frames again says so")
    func wishes() throws {
        let mine = try pretendJob(1, "Mine", .rendering) { ($0.submittedBy, $0.framesDone) = ("You", 3) }
        let theirs = try pretendJob(2, "Theirs", .rendering) { ($0.framesDone, $0.rerenders) = (3, 2) }
        #expect(!Reading.isFromAgent(mine) && Reading.isFromAgent(theirs))
        #expect(Wording.rerenders(theirs) == "Re-render of 2 frames" && Wording.rerenders(mine) == nil)
        #expect(ChangesForm.words(theirs).contains("Claude Code will see your note"))
        let paused = try pretendJob(3, "Still", .paused) { ($0.framesDone, $0.framesTotal) = (39, 240) }
        #expect(WhichJob.state(paused) == "Paused, 39 of 240")
    }

    @Test("Several renders: one is large, a click changes places, and the menu bar says how many")
    func several() async throws {
        let service = try busyQueue()
        let second = try pretendJob(41, "Closing shot", .rendering) { _ in }
        service.state.withLock { $0.status.rendering.append(second) }
        let queue = Queue(service)
        await queue.look()
        let first = MenuContent.split(queue.rendering, picked: nil)
        #expect(first.main?.job == JobID(12) && first.others.map(\.job) == [JobID(41)])
        let other = MenuContent.split(queue.rendering, picked: JobID(41))
        #expect(other.main?.job == JobID(41) && other.others.map(\.job) == [JobID(12)])
        #expect(MenuContent.split(queue.rendering, picked: JobID(99)).main?.job == JobID(12), "it has ended")
        #expect(MenuLabel.words(for: queue) == "40%, 1 more")
        #expect(MenuLabel.spoken(for: queue).hasPrefix("Bullpen, 2 renders running"))
    }

    @Test("All frame times are asked for only when there are new ones")
    func frameTimes() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        func timesAsked() -> Int { service.state.withLock { $0.asked.count { $0 == "every frame" } } }
        for _ in 0..<3 { await queue.look() }
        #expect(queue.frameTimes.count == 96 && timesAsked() == 1)
        service.state.withLock { $0.status.rendering[0].framesDone = 97 }
        for _ in 0..<2 { await queue.look() }
        #expect(timesAsked() == 2)
        // Rendered again, so there are as many as before.
        service.state.withLock { $0.status.rendering[0].latestFrame?.at += 60 }
        for _ in 0..<2 { await queue.look() }
        #expect(timesAsked() == 3)
        // One from an issue that is in no list any more.
        service.state.withLock {
            $0.older = [pretendJob(3, "Old shot", .failed) { ($0.framesDone, $0.framesTotal) = (5, 9) }]
        }
        queue.open(JobID(3))
        #expect(queue.current == JobID(3))
        for _ in 0..<4 { await queue.look() }
        #expect(queue.shown?.name == "Old shot" && timesAsked() == 4)
    }

    @Test("Programs and history are asked for only by the screen that shows them")
    func onlyWhatIsShown() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        #expect(queue.mac?.programs == nil && queue.issues == nil)
        queue.screen = .mac
        await queue.look()
        #expect(queue.mac?.programs?.count == 3 && queue.issues?.issues.count == 3)
    }

    @Test("When the service goes away nothing old stays on screen, and it comes back by itself")
    func unreachable() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        service.state.withLock { $0.unreachable = .notRunning }
        await queue.look()
        #expect(
            queue.connection == .notRunning && queue.status == nil && queue.shown == nil && queue.mac == nil)
        service.state.withLock { $0.unreachable = .notAllowed }
        await queue.look()
        #expect(queue.connection == .refused("This app isn't allowed to reach the Bullpen service."))
        service.state.withLock { $0.unreachable = nil }
        await queue.look()
        #expect(queue.connection == .connected && queue.shown?.job == JobID(12))
    }

    @Test("Moving a job up or down puts it behind the right one")
    func move() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        await queue.move(JobID(15), by: -1)
        // Job 14 stands between them and needs approval. Behind it, a job would wait for as long as that takes.
        await queue.move(JobID(13), by: 1)
        await queue.move(JobID(14), by: -1)
        // At the ends there is nowhere to go.
        await queue.move(JobID(13), by: -1)
        await queue.move(JobID(15), by: 1)
        #expect(service.state.withLock { $0.changes } == ["15 next", "13 after:15"])
    }

    @Test("A refusal says why, until something works")
    func refusal() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        let why = "Export can't pause, because it runs as one piece. It can be cancelled"
        service.state.withLock { $0.refusal = Problem(.notPossibleNow, why) }
        await queue.control(JobID(12), .pause)
        #expect(queue.problem == why)
        service.state.withLock { $0.refusal = nil }
        await queue.control(JobID(12), .pause)
        #expect(queue.problem == nil && service.state.withLock { $0.changes } == ["pause 12"])
    }

    @Test("However often somebody clicks, it asks at the same pace afterwards")
    func pace() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        let app = Task { await queue.follow() }
        let window = Task { await queue.whileShown() }
        while queue.connection != .connected { try await Task.sleep(for: .milliseconds(10)) }
        for id in [13, 14, 15, 12, 13, 14, 15, 13] {
            queue.pick(JobID(id))
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(queue.shown?.job == JobID(13), "a click shows the job right away")
        func looks() -> Int { service.state.withLock { $0.asked.count { $0 == StatusAsk.name } } }
        let before = looks()
        try await Task.sleep(for: .milliseconds(2500))
        #expect(looks() - before <= 4)
        #expect(looks() > before, "it goes on while somebody looks")
        window.cancel()
        await window.value
        // Without a window it looks now and then, for the menu bar item and notifications.
        try await Task.sleep(for: .milliseconds(1200))
        let hidden = looks()
        try await Task.sleep(for: .milliseconds(2500))
        #expect(looks() == hidden)
        app.cancel()
        await app.value
    }

    @Test("A request is shown beside its job, answered once, and gone afterwards")
    func requests() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        let request = try #require(queue.requests.first)
        #expect(queue.request == nil, "nobody has picked it")
        queue.pick(request)
        await queue.look()
        #expect(queue.request?.id == 3 && queue.shown?.job == JobID(15))
        service.state.withLock { $0.refusal = Problem(.notPossibleNow, "Not now") }
        await queue.answer(3, allows: true)
        #expect(queue.problem == "Not now" && queue.requests.count == 1)
        service.state.withLock { $0.refusal = nil }
        await queue.answer(3, allows: true)
        #expect(queue.requests.isEmpty && queue.request == nil && queue.problem == nil)
        #expect(service.state.withLock { $0.changes } == ["allow request 3"])
        // Picking a job leaves the request.
        queue.pick(JobID(14))
        #expect(queue.pickedRequest == nil)
        await queue.control(JobID(14), .cancel, why: "Changes requested: The moon is too bright")
        #expect(
            service.state.withLock { $0.changes }.last
                == "cancel 14: Changes requested: The moon is too bright")
    }

    @Test("What would happen is told in order, and only as far as it is known")
    func consequences() throws {
        let status = try busyQueue().state.withLock { $0.status }
        var request = try #require(status.requests?.first)
        let steps = Consequences(request, in: status).steps
        #expect(
            steps.map(\.title) == [
                "Opening shot pauses after the current frame", "Title card renders",
                "Opening shot resumes afterwards",
            ])
        #expect(steps[0].detail == "All 96 finished frames are kept.")
        #expect(steps[2].detail?.contains(", instead of ") == true)
        request.effect?.changes[0].finishThen = nil
        #expect(Consequences(request, in: status).steps.count == 2, "nobody knows when the card is done")
        (request.kind, request.effect, request.job, request.name) = (
            .init(.cancel), nil, JobID(12), "Opening shot"
        )
        #expect(
            Consequences(request, in: status).steps == [
                .init(title: "Opening shot ends right away", detail: "All 96 finished frames are kept.")
            ])
        // One that hasn't begun has no frame to finish.
        let waiting = try #require(status.line.first { $0.state == .waiting })
        for (action, title) in [
            (ControlAsk.Action.pause, "stays paused until someone resumes it"),
            (.stopAfterFrame, "ends right away"),
        ] {
            (request.kind, request.job, request.name) = (.init(action), waiting.job, waiting.name)
            #expect(Consequences(request, in: status).steps.map(\.title) == ["\(waiting.name) \(title)"])
        }
        (request.kind, request.job, request.name) = (.init(.pause), JobID(12), "Opening shot")
        #expect(
            Consequences(request, in: status).steps.map(\.title) == ["Opening shot pauses after its frame"])
    }

    @Test("A request says whose job it is about, unless it is their own")
    func askers() {
        func asker(_ owner: String?) -> String {
            Wording.asker(
                ChangeRequest(
                    id: 1, state: .open, kind: .move, job: JobID(1), name: "Shot", requestedBy: "Codex",
                    ownedBy: owner, at: Date()))
        }
        #expect(asker(nil) == "Requested by Codex")
        #expect(asker("Claude Code") == "Requested by Codex, about a job from Claude Code")
        #expect(asker("You") == "Requested by Codex, about your job")
        #expect(asker("Codex") == "Requested by Codex, about a job from another Codex")
    }

    /// The first render ends, and the next job in line begins.
    private func goOn(_ service: PretendService) {
        service.state.withLock { state in
            var done = state.status.rendering.removeFirst()
            done.state = .finished
            state.status.ended.insert(done, at: 0)
            var next = state.status.line.remove(at: state.status.line.firstIndex { $0.state == .waiting }!)
            next.state = .rendering
            state.status.rendering = [next]
        }
    }

    @Test("What somebody writes about a job never reaches the next one, and isn't lost")
    func staysWhileWriting() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        let first = JobID(12)
        #expect(queue.current == first && queue.picked == nil)
        queue.writingAbout = first
        queue.changes[first] = "Warmer light"
        goOn(service)
        await queue.look()
        #expect(queue.current == first && queue.shown?.job == first && queue.shown?.hasEnded == true)
        #expect(ChangesForm.words(try #require(queue.shown)).hasPrefix("The job has ended in the meantime"))
        #expect(queue.isInUse, "so the app doesn't open again and lose it")
        // Refused, it stays there.
        service.state.withLock { $0.refusal = Problem(.notPossibleNow, "Opening shot has ended already") }
        await queue.requestChanges(in: first)
        #expect(queue.changes[first] == "Warmer light" && service.state.withLock { $0.changes }.isEmpty)
        #expect(queue.writingAbout == first)
        let ended = try #require(queue.shown)
        #expect(JobNumbers.takesChanges(ended, writingAbout: first) && !JobNumbers.takesChanges(ended))
        #expect(!ChangesForm.canSend("Warmer light", about: ended))
        // Once its box is closed, nobody could reach the words again.
        queue.writingAbout = nil
        await queue.look()
        #expect(queue.changes.isEmpty && !queue.isInUse)
        let next = try #require(queue.rendering.first?.job)
        #expect(queue.current == next && next != first, "then it goes on with what renders")
        #expect(queue.changes[next] == nil)
        service.state.withLock { $0.refusal = nil }
        (queue.writingAbout, queue.changes) = (next, [next: "Slower"])
        #expect(ChangesForm.canSend("Slower", about: queue.rendering[0]))
        #expect(!ChangesForm.canSend(" \n", about: queue.rendering[0]))
        // Closed and opened again, the words of a job that goes on are still there.
        queue.writingAbout = nil
        #expect(queue.changes[next] == "Slower")
        queue.writingAbout = next
        await queue.requestChanges(in: next)
        #expect(service.state.withLock { $0.changes } == ["cancel \(next): Changes requested: Slower"])
        #expect(queue.changes.isEmpty && queue.writingAbout == nil)
        // The same if the job ends later.
        queue.changes[next] = "Darker"
        service.state.withLock { state in
            var done = state.status.rendering.removeFirst()
            done.state = .finished
            state.status.ended.insert(done, at: 0)
        }
        await queue.look()
        #expect(queue.changes.isEmpty)
        // Whoever picks another job has closed the box.
        queue.writingAbout = next
        queue.pick(JobID(11))
        #expect(queue.writingAbout == nil && queue.current == JobID(11))
    }

    @Test("The numbers of one job never turn into those of another")
    func numbersOfTheirOwn() async throws {
        let service = try busyQueue()
        service.state.withLock { state in
            let next = state.status.line.firstIndex { $0.job == JobID(13) }!
            (state.status.line[next].framesDone, state.status.line[next].framesTotal) = (3, 240)
            state.details[JobID(13)] = .init()
        }
        let queue = Queue(service)
        // Both have been on screen, so going back shows all of it at once.
        for job in [13, 12] {
            queue.pick(JobID(job))
            await queue.look()
        }
        let size = CGSize(width: 1360, height: 880)
        let view = NSHostingView(rootView: LiveScreen(queue: queue, headings: Headings(isPlain: false)))
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.contentView = view
        view.frame = CGRect(origin: .zero, size: size)
        /// The numbers below the chart and in the right column.
        func numbers(after seconds: Double) async throws -> [Data] {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .seconds(seconds))
            view.layoutSubtreeIfNeeded()
            return try [
                CGRect(x: 830, y: 0, width: 250, height: 880), CGRect(x: 1090, y: 0, width: 270, height: 880),
            ].map { part in
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: part))
                view.cacheDisplay(in: part, to: bitmap)
                return try #require(bitmap.tiffRepresentation)
            }
        }
        let before = try await numbers(after: 1.5)
        queue.pick(JobID(13))
        let atOnce = try await numbers(after: 0.15)
        let later = try await numbers(after: 1.5)
        for part in 0...1 { #expect(atOnce[part] == later[part] && before[part] != later[part]) }
    }

    @Test("A request stands beside the job that it is about, also when that job takes a break")
    func requestKeepsItsJob() async throws {
        let service = try busyQueue()
        let request = ChangeRequest(
            id: 9, state: .open, kind: .init(.cancel), job: JobID(12), name: "Opening shot",
            requestedBy: "Codex", ownedBy: "Claude Code", at: Date())
        service.state.withLock { $0.status.requests = [request] }
        let queue = Queue(service)
        await queue.look()
        queue.pick(try #require(queue.requests.first { $0.id == 9 }))
        goOn(service)
        await queue.look()
        #expect(queue.request?.id == 9 && queue.current == JobID(12))
        queue.pick(JobID(11))
        #expect(queue.request == nil && queue.current == JobID(11))
    }

    @Test("The right column fills its place, also when there is nothing to fill it with")
    func emptyColumns() async throws {
        let service = try busyQueue()
        service.state.withLock { state in
            state.status.rendering = [scriptTurn(.rendering)]
            state.details[JobID(21)] = .init()
        }
        let queue = Queue(service)
        await queue.look()
        /// How wide a column is where it has 270 points.
        func width(of column: some View) async throws -> CGFloat? {
            var width: CGFloat?
            let view = NSHostingView(
                rootView: column.onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
                    .frame(width: 270, height: 600))
            view.frame = CGRect(x: 0, y: 0, width: 270, height: 600)
            let window = NSWindow(
                contentRect: CGRect(x: -9000, y: -9000, width: 270, height: 600), styleMask: [.borderless],
                backing: .buffered, defer: false)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            return width
        }
        #expect(try await width(of: JobNumbers(job: try #require(queue.shown), queue: queue)) == 270)
        // Nothing would happen beyond the answer itself, so there are no steps to list.
        let request = ChangeRequest(
            id: 9, state: .open, kind: .init(.resume), job: JobID(21), name: "Bake", requestedBy: "Codex",
            at: Date())
        #expect(try await width(of: RequestPanel(request: request, queue: queue)) == 270)
    }

    @Test(
        "A job without frames says when it started, how long it has waited as of the last look, or how long it took"
    )
    func timeSince() async throws {
        let now = Date()
        func words(_ job: JobReport) -> String? {
            Wording.since(job, now: now).map { "\($0.name) \($0.time)" }
        }
        var job = scriptTurn(.waiting)
        job.addedAt = now.addingTimeInterval(-720)
        #expect(words(job) == "Waiting for 12 min")
        (job.state, job.startedAt) = (.rendering, now.addingTimeInterval(-240))
        #expect(words(job) == "Started \(Reading.day(now.addingTimeInterval(-240), now: now))")
        // It ran before, so the time since it was added isn't all waiting.
        job.state = .waiting
        #expect(words(job) == nil)
        (job.state, job.endedAt, job.took) = (.finished, now, 240)
        #expect(words(job) == "Took 4 min")
        // It was resumed after it had ended, so its start is too long ago to say anything.
        job.took = nil
        #expect(words(job) == nil)
        let queue = Queue(try busyQueue())
        await queue.look()
        let first = queue.lookedAt
        await queue.look()
        #expect(queue.lookedAt > first)
    }

    @Test("It tells what happened once, and nothing that was so before it looked")
    func news() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        var heard: [News] = []
        queue.onNews = { heard += $0 }
        await queue.look()
        await queue.look()
        #expect(heard.isEmpty, "the test frames and the request were already there")
        func change(_ work: (inout StatusAsk.Answer) -> Void) async -> [String] {
            heard = []
            service.state.withLock { work(&$0.status) }
            for _ in 0..<2 { await queue.look() }
            return heard.map { "\($0.kind.rawValue): \($0.title)" }
        }
        #expect(
            await change {
                var job = $0.line.remove(at: 0)
                (job.state, job.endedAt, job.framesDone) = (.finished, Date(), 1)
                $0.ended.insert(job, at: 0)
            } == ["finished: Logo, still is completed"])
        #expect(
            await change { ($0.line[1].reason, $0.line[1].needsAnswer) = ("The drive is full", true) } == [
                "needs_you: Title card needs attention"
            ])
        #expect(
            await change {
                ($0.rendering[0].state, $0.rendering[0].reason) = (
                    .needsApproval, "The test frames are ready"
                )
                $0.line.append($0.rendering.removeFirst())
            } == ["first_frames: Opening shot is ready to review"])
        // One that somebody cancels or pauses themselves is no news.
        #expect(await change { ($0.line[1].state, $0.line[1].reason) = (.cancelled, nil) }.isEmpty)
        let request = ChangeRequest(
            id: 9, state: .open, kind: .init(.cancel), job: JobID(12), name: "Opening shot",
            requestedBy: "Codex", ownedBy: "Claude Code",
            at: Date())
        #expect(await change { $0.requests!.append(request) } == ["needs_you: Cancel Opening shot?"])
        #expect(
            heard.first?.text == "Requested by Codex, about a job from Claude Code"
                && heard.first?.id == "request-9")
    }

    @Test("An earlier job fills in the form, and nothing that somebody has typed goes without a question")
    func submitAgain() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        var (questions, answer) = ([String](), false)
        queue.confirms = { question in
            questions.append(question.title)
            return answer
        }
        await queue.submitAgain(JobID(11))
        #expect(queue.screen == .new && queue.draft.origin?.job.name == "Opening test")
        #expect(queue.draft.scene == "/tmp/scene.blend" && queue.draft.folder == "/shots/tests_v008")
        #expect(
            queue.draft.folderNote == "A new folder, so that the frames of job 11 stay where they are.")
        // Whoever types the old folder back in gets it.
        queue.draft.folder = "/shots/tests_v007"
        #expect(queue.draft.folderNote == nil)
        queue.draft.folder = "/shots/tests_v008"
        await queue.submitAgain(JobID(12))
        #expect(questions.isEmpty, "nobody has changed anything")
        #expect(
            queue.draft.folderNote
                == "A new folder, because job 12 hasn't ended and saves its frames in /Volumes/Renders/opening."
        )
        queue.draft.frames = "10"
        let typed = queue.draft
        await queue.submitAgain(JobID(11))
        await queue.clearDraft()
        #expect(questions == ["Replace what's filled in under New render?", "Clear the form?"])
        #expect(queue.draft == typed)
        answer = true
        await queue.clearDraft()
        #expect(queue.draft.origin == nil && queue.draft.scene.isEmpty && !queue.isInUse)
        await queue.submitAgain(JobID(99))
        #expect(queue.problem == "There is no job 99" && queue.draft.origin == nil)
    }

    @Test("A note is saved on its own, and never over one that somebody else has written meanwhile")
    func notes() async throws {
        let service = try busyQueue()
        let (queue, job) = (Queue(service), JobID(12))
        queue.noteDelay = .milliseconds(20)
        func note(_ text: String?) { service.state.withLock { $0.status.rendering[0].note = text } }
        func kept() -> String? { service.state.withLock { $0.status.rendering[0].note } }
        note("Night version")
        await queue.look()
        #expect(queue.notes[job]?.text == "Night version" && queue.notes[job]?.isSaved == false)
        queue.type(note: "Check 88", on: job)
        #expect(queue.isInUse && queue.hasUnsavedNotes && kept() == "Night version")
        for _ in 0..<200 where queue.hasUnsavedNotes { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kept() == "Check 88" && !queue.isInUse && queue.shown?.note == "Check 88")

        // An agent writes while somebody types.
        queue.noteDelay = .seconds(600)
        queue.type(note: "Mine", on: job)
        note("Theirs")
        await queue.saveNote(of: job)
        #expect(kept() == "Theirs" && queue.notes[job]?.newer == "Theirs" && queue.notes[job]?.text == "Mine")
        await queue.saveNote(of: job)
        #expect(kept() == "Theirs", "it waits for an answer")
        await queue.keepMyNote(on: job)
        #expect(kept() == "Mine" && queue.notes[job]?.newer == nil && queue.notes[job]?.isSaved == true)
        queue.type(note: "Mine again", on: job)
        note("Theirs again")
        await queue.look()
        #expect(queue.notes[job]?.newer == "Theirs again" && queue.notes[job]?.text == "Mine again")
        queue.useNewerNote(on: job)
        #expect(queue.notes[job]?.text == "Theirs again" && !queue.isInUse)
        // Nothing typed is in the way of a new one.
        note("Newest")
        await queue.look()
        #expect(queue.notes[job]?.text == "Newest")

        // What can't be saved stays in the field, also while another job is on screen.
        queue.type(note: "Offline", on: job)
        service.state.withLock { $0.unreachable = .notRunning }
        await queue.saveNote(of: job)
        #expect(queue.notes[job]?.problem == "The Bullpen service can't be reached.")
        service.state.withLock { $0.unreachable = nil }
        queue.pick(JobID(13))
        await queue.look()
        #expect(kept() == "Offline")
        queue.pick(job)
        await queue.look()
        // Whoever quits right after typing loses nothing.
        queue.type(note: "Last words", on: job)
        await withCheckedContinuation { done in
            let answer = Quitting.answer(for: queue, asking: { false }) { _ in done.resume() }
            #expect(answer == .terminateLater)
        }
        #expect(kept() == "Last words")
        queue.type(note: " \n", on: job)
        await queue.saveNote(of: job)
        #expect(kept() == nil && queue.notes[job]?.isSaved == true && !queue.isInUse, "an empty one is none")
    }

    @Test("Quitting asks first if a note would be lost, whatever keeps it from being saved")
    func quitWithNotes() async throws {
        let service = try busyQueue()
        let (queue, job) = (Queue(service), JobID(12))
        queue.noteDelay = .seconds(600)
        func note() -> String? { service.state.withLock { $0.status.rendering[0].note } }
        func quit(_ isSure: Bool = false) async -> (ended: Bool, asked: [Question]) {
            var asked: [Question] = []
            let ended = await withCheckedContinuation { over in
                let answer = Quitting.answer(
                    for: queue, asking: { false },
                    aboutNotes: {
                        asked.append($0)
                        return isSure
                    }, done: { over.resume(returning: $0) })
                #expect(answer == .terminateLater)
            }
            return (ended, asked)
        }
        await queue.look()
        queue.type(note: "In time", on: job)
        #expect(await quit() == (true, []) && note() == "In time", "what can be saved needs no question")

        // The service is away.
        queue.type(note: "Offline", on: job)
        service.state.withLock { $0.unreachable = .notRunning }
        var (ended, asked) = await quit()
        #expect(!ended && queue.notes[job]?.text == "Offline")
        #expect(asked.map(\.title) == ["Your note on job 12 isn't saved"])
        #expect(asked.first?.buttons == ["Cancel", "Quit Anyway"])
        // Nobody has touched it since.
        (ended, asked) = await quit(true)
        #expect(ended && asked.count == 1)
        service.state.withLock { $0.unreachable = nil }

        // The service refuses it.
        service.state.withLock {
            $0.refusal = Problem(.badRequest, "A note can have up to 10,000 characters")
        }
        queue.type(note: "Too long", on: job)
        (ended, asked) = await quit()
        #expect(!ended && asked.count == 1 && note() == "In time")
        // It answers too late.
        service.state.withLock { ($0.refusal, $0.delays["note"]) = (nil, .seconds(4)) }
        (ended, asked) = await quit()
        #expect(!ended && asked.count == 1)
        while queue.notes[job]?.isSaving == true { try await Task.sleep(for: .milliseconds(50)) }
        #expect(note() == "Too long")
        // Somebody else has changed it.
        service.state.withLock { ($0.delays["note"], $0.status.rendering[0].note) = (nil, "Theirs") }
        queue.type(note: "Mine", on: job)
        (ended, asked) = await quit()
        #expect(!ended && asked.count == 1 && note() == "Theirs" && queue.notes[job]?.newer == "Theirs")
        queue.useNewerNote(on: job)
        #expect(Quitting.answer(for: queue, asking: { false }, done: { _ in }) == .terminateNow)
        #expect(
            Question(quittingWithNotesOn: [JobID(3), JobID(12)]).title
                == "Your notes on jobs 3 and 12 aren't saved")
    }

    @Test("A service that doesn't compare notes never gets one that would overwrite a newer one")
    func noteForOlderService() async throws {
        let service = try busyQueue()
        service.state.withLock { $0.version = ProtocolVersion(major: 1, minor: 1) }
        let (queue, job) = (Queue(service), JobID(12))
        queue.noteDelay = .seconds(600)
        func note() -> String? { service.state.withLock { $0.status.rendering[0].note } }
        await queue.look()
        queue.type(note: "First", on: job)
        await queue.saveNote(of: job)
        #expect(note() == "First" && queue.notes[job]?.isSaved == true)
        queue.type(note: "Mine", on: job)
        service.state.withLock { $0.status.rendering[0].note = "Theirs" }
        await queue.saveNote(of: job)
        #expect(note() == "Theirs" && queue.notes[job]?.newer == "Theirs" && queue.notes[job]?.text == "Mine")
        await queue.keepMyNote(on: job)
        #expect(note() == "Mine")
    }

    @Test("An answer from before a note was saved doesn't bring the old one back")
    func lateAnswer() async throws {
        let service = try busyQueue()
        let (queue, job) = (Queue(service), JobID(12))
        queue.noteDelay = .seconds(600)
        await queue.look()
        service.state.withLock { ($0.delays["show"], $0.asked) = (.milliseconds(300), []) }
        let look = Task { await queue.look() }
        while !service.state.withLock({ $0.asked.contains("status") }) { await Task.yield() }
        try await Task.sleep(for: .milliseconds(50))
        queue.type(note: "New", on: job)
        await queue.saveNote(of: job)
        service.state.withLock { $0.status.rendering[0].note = "Old" }
        await look.value
        #expect(queue.notes[job]?.text == "New" && queue.notes[job]?.newer == nil)
    }

    @Test("A new render is added as it was filled in, and nothing typed is lost if that fails")
    func newRender() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        queue.screen = .new
        await #expect(throws: NewRender.Incomplete.self) { _ = try await queue.preview() }
        queue.draft.source = .command
        (queue.draft.command, queue.draft.directory) = ("./render.sh 'shot 7'", "/tmp")
        let preview = try await queue.preview()
        #expect(preview.line?.last == .some(nil))
        #expect(
            NewRenderScreen.words(preview, queue.draft, queue.unfinished)
                == "Waiting for Title card to finish")
        var behind = queue.draft
        behind.waitsFor = JobID(14)
        #expect(
            NewRenderScreen.words(preview, behind, queue.unfinished)
                == "Waiting for Title card to finish. This job starts even if that one fails or is cancelled")
        queue.draft.priority = .first
        #expect(
            NewRenderScreen.words(try await queue.preview(), queue.draft, queue.unfinished)
                == "Starts once Opening shot has finished the current frame")
        service.state.withLock { $0.refusal = Problem(.badRequest, "A name can have up to 200 characters") }
        let draft = queue.draft
        await queue.add()
        #expect(queue.problem == "A name can have up to 200 characters" && queue.draft == draft)
        #expect(queue.screen == .new)
        service.state.withLock { $0.refusal = nil }
        await queue.add()
        #expect(service.state.withLock { $0.changes } == ["add ./render.sh 'shot 7'"])
        // What the settings say stays.
        var fresh = NewRender()
        fresh.hasUsualPlace = true
        #expect(queue.screen == .live && queue.current == JobID(77) && queue.draft == fresh)
    }

    @Test(
        "Search finds jobs and frames, opens them on the Live screen, and leaves no trace when it is cleared")
    func search() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        queue.screen = .settings
        queue.search = "title"
        await queue.find()
        #expect(queue.screen == .live && queue.found?.jobs.map(\.name) == ["Title card"])
        await queue.openFirstFound()
        #expect(queue.shown?.name == "Title card")
        queue.search = "88"
        await queue.find()
        await queue.openFirstFound()
        #expect(queue.current == JobID(12) && queue.pickedOlderFrame?.frame == 88)
        // It stays, also when that render ends and another one begins.
        service.state.withLock {
            var done = $0.status.rendering.removeFirst()
            (done.state, done.endedAt) = (.finished, Date())
            $0.status.ended.insert(done, at: 0)
        }
        await queue.look()
        #expect(queue.shown?.job == JobID(12) && queue.pickedOlderFrame?.frame == 88)
        // Return opens what is typed now, not what was found before.
        queue.search = "export"
        await queue.openFirstFound()
        #expect(queue.shown?.name == "Export")
        // Another job begins with its newest frame.
        queue.pick(try #require(queue.waiting.first).job)
        #expect(queue.pickedOlderFrame == nil)
        queue.search = "nothing like it"
        await queue.find()
        #expect(queue.found?.jobs.isEmpty == true && queue.isSearching)
        service.state.withLock { $0.unreachable = .notRunning }
        queue.search = "title"
        await queue.find()
        #expect(queue.found == nil && queue.hasSearched, "old results would look like the answer")
        service.state.withLock { $0.unreachable = nil }
        queue.search = "  "
        await queue.find()
        #expect(queue.found == nil && !queue.isSearching)
        await queue.openLog(of: JobID(12))
        #expect(queue.logOf?.id == JobID(12))
        #expect(try await queue.log(of: JobID(12), after: 1).map(\.text) == ["Started"])
    }

    @Test("After a search, the newest frame of the render that runs leads on to the next render")
    func showNewest() async throws {
        let queue = Queue(try busyQueue())
        await queue.look()
        queue.search = "88"
        await queue.find()
        await queue.openFirstFound()
        #expect(queue.picked == JobID(12))
        queue.showNewestFrame()
        #expect(queue.picked == nil && queue.current == JobID(12) && queue.pickedOlderFrame == nil)
    }

    @Test("A hot night doesn't push a crash off the screen")
    func issues() {
        func issue(_ kind: String, _ hours: Double) -> IssuesAsk.Issue {
            .init(at: Date(timeIntervalSince1970: -hours * 3600), kind: kind, text: "")
        }
        let night =
            (1...20).map { issue("hot", Double($0)) } + [issue("failed", 30), issue("low_memory", 40)]
        #expect(Issues.shown(night).map(\.kind) == ["hot", "hot", "failed", "low_memory"])
        #expect(Issues.shown([]).isEmpty)
    }

    @Test("A preview of a long queue shows the start and where the new job is")
    func nearby() {
        func shown(_ count: Int, new: Int) -> [Int] {
            let places = (1...count).map {
                NewRenderScreen.Place(place: $0, name: "\($0)", detail: "", isNew: $0 == new)
            }
            return NewRenderScreen.nearby(places).map(\.place)
        }
        #expect(shown(7, new: 7) == Array(1...7))
        #expect(shown(40, new: 40) == [1, 2, 3, 39, 40] && shown(40, new: 20) == [1, 2, 3, 19, 20, 21])
        #expect(shown(40, new: 1) == [1, 2, 3])
    }

    @Test("What happened between two looks, or while the service was away, is told too")
    func newsAfterAWhile() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        var heard: [String] = []
        queue.onNews = { heard += $0.map(\.title) }
        await queue.look()
        func job(_ number: Int, addedAt: Date) -> JobReport {
            var job = JobReport(
                job: JobID(number), name: "Job \(number)", state: .failed, submittedBy: "Codex",
                addedAt: addedAt,
                command: ["x"])
            job.endedAt = Date()
            return job
        }
        service.state.withLock {
            // The service sends whole seconds.
            let second = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            $0.status.ended = [job(91, addedAt: second), job(3, addedAt: Date(timeIntervalSinceNow: -9e5))]
        }
        await queue.look()
        #expect(heard == ["Job 91 failed"], "the other one is old, and only back in the list")
        service.state.withLock { $0.unreachable = .notRunning }
        await queue.look()
        service.state.withLock {
            $0.unreachable = nil
            var done = $0.status.rendering.removeFirst()
            (done.state, done.endedAt) = (.finished, Date())
            $0.status.ended.insert(done, at: 0)
        }
        await queue.look()
        #expect(heard == ["Job 91 failed", "Opening shot is completed"])
    }

    @Test("A button says what happens, and a notification has the same ones")
    func buttons() {
        func request(_ kind: ChangeRequest.Kind, _ placement: Placement? = nil) -> ChangeRequest {
            ChangeRequest(
                id: 1, state: .open, kind: kind, job: JobID(1), name: "Shot", placement: placement,
                requestedBy: "Codex", at: Date())
        }
        let places: [(Placement, String)] = [
            (.first, "Move ahead"), (.byHand(.next), "Move ahead"), (.byHand(.after(JobID(2))), "Move ahead"),
            (.background, "Move to background"), (.byHand(.hold), "Put on hold"),
            (.automatic, "Let Bullpen decide"),
        ]
        for (place, words) in places { #expect(Wording.allows(request(.move, place)) == words) }
        #expect(Wording.allows(request(.init(.resumeReplacing))) == "Replace and resume")
        #expect(Wording.allows(request(.init(rawValue: "new"))) == "Allow it")
        let all =
            places.map { request(.move, $0.0) } + ControlAsk.Action.allCases.map { request(.init($0)) }
            + [request(.move), request(.rerender), request(.init(rawValue: "new"))]
        for one in all {
            let category = Notifications.categories.first { $0.identifier == Notifications.category(of: one) }
            #expect(category?.actions.map(\.title) == [Wording.allows(one), Wording.declines(one)])
        }
        #expect(all.allSatisfy { Wording.allows($0) != Wording.declines($0) })
    }

    @Test("The menu bar says how far the render is, or that it is paused")
    func menuBar() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        #expect(MenuLabel.words(for: queue) == nil)
        await queue.look()
        #expect(MenuLabel.words(for: queue) == "40%")
        service.state.withLock {
            var job = $0.status.rendering.removeFirst()
            (job.state, job.startedAt) = (.paused, Date())
            $0.status.line.insert(job, at: 0)
        }
        await queue.look()
        #expect(MenuLabel.words(for: queue) == "Paused" && queue.paused?.job == JobID(12))
    }

    @Test("It follows the queue until its window is gone")
    func follow() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        let window = Task { await queue.follow() }
        while queue.connection != .connected { await Task.yield() }
        window.cancel()
        await window.value
    }
}

@Suite("The timing chart")
struct TimingTests {
    private func times(_ seconds: [Int: Double]) -> [JobReport.Details.FrameTime] {
        seconds.map { .init(frame: $0, seconds: $1) }
    }

    @Test(
        "Each frame has a bar in its own place, whatever the order they finished in, and slow ones stand out")
    func bars() {
        let timing = Timing(
            frames: FrameSet(1...12), times: times([1: 10, 2: 11, 5: 10, 9: 40, 12: 9]), rendering: 6, done: 5
        )
        #expect(timing.bars.map(\.seconds) == [10, 11, nil, nil, 10, nil, nil, nil, 40, nil, nil, 9])
        #expect(timing.bars.indices.filter { timing.bars[$0].isSlow } == [8])
        #expect(timing.words(for: 8) == "Frame 9: 40 s to render")
        #expect(timing.words(for: 2) == "Frame 3: no render time")
        #expect(timing.words(for: 12) == nil)
    }

    @Test("A long job shares its bars, and says so")
    func longJob() {
        let timing = Timing(
            frames: FrameSet(1...2400), times: (1...10).map { .init(frame: $0, seconds: Double($0)) },
            rendering: 11, done: 10)
        #expect(timing.bars.count == Timing.mostBars)
        #expect(timing.words(for: 0) == "Frames 1 to 10: 5.5 s per frame")
    }

    @Test("A bar shows its first finished frame, and the arrow keys pass those without one")
    func finishedBars() {
        let timing = Timing(
            frames: FrameSet(1...480), times: times([2: 10, 240: 11, 480: 12]), rendering: 3, done: 3)
        let there = timing.bars.indices.filter { timing.bars[$0].finished != nil }
        #expect(there.map { timing.bars[$0].finished } == [2, 240, 480])
        #expect(
            timing.next(from: there[0], by: 1) == there[1] && timing.next(from: there[2], by: -1) == there[1])
        #expect(timing.next(from: nil, by: 1) == there[0] && timing.next(from: nil, by: -1) == there[2])
        #expect(timing.next(from: there[2], by: 1) == nil && timing.next(from: there[0], by: -1) == nil)
    }

    @Test("A job that waits because files are in the way asks in full, and has a button for replacing them")
    @MainActor
    func filesInTheWay() async throws {
        var job = try pretendJob(7, "Shot", .paused) {
            $0.reason =
                "Frame 2 is rendered, but 2.png already exists. Move that file and resume the job, or replace it and keep the previous version:  bullpen resume 7 --replace"
        }
        #expect(JobScreen.actions(for: job).map(\.title) == ["Resume", "Cancel job"])
        job.framesInTheWay = FrameSet([2])
        #expect(JobScreen.actions(for: job).map(\.action) == [.resumeReplacing, .resume, .cancel])
        #expect(
            Wording.filesInTheWay(job)
                == "Frame 2 is rendered, but 2.png already exists. Move that file and resume the job, or replace it and keep the previous version."
        )
        #expect(Wording.activity(job) == "Paused, because files with the same names already exist")
        // The same frame can wait while the job is paused for something else.
        job.reason = "Waiting for power, the battery is at 15%"
        #expect(Wording.filesInTheWay(job) == nil)
        #expect(Wording.activity(job) == "Waiting for power, the battery is at 15%")
        #expect(Wording.framesWaiting(job) == nil, "the service warns about it")
        job.needsAnswer = true
        #expect(Wording.framesWaiting(job)?.hasPrefix("Frame 2 is rendered, but the output folder") == true)
        job.state = .cancelled
        #expect(JobScreen.actions(for: job).map(\.action) == [.resumeReplacing, .resume])
    }

    @Test("If the scene has changed since the test frames, the review says so and offers new ones") @MainActor
    func changedScene() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        queue.pick(JobID(14))
        await queue.look()
        let closing = try #require(queue.shown)
        #expect(closing.job == JobID(14) && !queue.hasSceneChanged(closing))
        // Nobody could see it before, such as in a linked file. The choice comes up beside the frames.
        service.state.withLock { $0.isSceneChanged = true }
        queue.pick(JobID(12))
        await queue.control(JobID(14), .approve)
        await queue.look()
        #expect(queue.current == JobID(14) && queue.problem == nil && queue.hasSceneChanged(closing))
        #expect(service.state.withLock { $0.changes }.isEmpty, "nothing is approved yet")
        var doubtful = closing
        doubtful.details?.warnings = ["This scene has a simulation that isn't baked"]
        let notices = ReviewScreen.notices(doubtful, isChanged: true)
        #expect(
            notices.suffix(2) == [
                ReviewScreen.changed(closing), "This scene has a simulation that isn't baked",
            ])
        // New test frames can also come from the command.
        var others = closing
        others.details?.testResults = [.init(frame: 1, file: "1.png", seconds: 9, at: Date())]
        #expect(!queue.hasSceneChanged(others))
        await queue.renderNewTests(of: closing)
        #expect(!queue.hasSceneChanged(closing))
        // An agent asked for it, and the owner says yes.
        service.state.withLock {
            $0.status.requests = [
                ChangeRequest(
                    id: 9, state: .open, kind: .init(.approve), job: JobID(14), name: "Closing shot",
                    requestedBy: "Codex", at: Date())
            ]
        }
        await queue.look()
        queue.pick(JobID(12))
        await queue.answer(9, allows: true)
        await queue.look()
        #expect(queue.current == JobID(14) && queue.problem == nil && queue.hasSceneChanged(closing))
        await queue.approve(JobID(14), evenIfChanged: true)
        #expect(service.state.withLock { $0.changes }.last == "approve 14 changed")
        // Saved again: that much is known without asking.
        var saved = closing
        saved.details?.scene?.changedAt = Date()
        #expect(queue.hasSceneChanged(saved))
        #expect(
            ReviewScreen.changed(saved).hasPrefix("The scene was saved again today at")
                && ReviewScreen.changed(closing).hasPrefix("The scene, or a file it uses, has changed since"))
    }

    @Test("Nine innings cover every frame once, and a job with fewer frames has none")
    func innings() {
        let timing = Timing(
            frames: FrameSet(1...20), times: (1...4).map { .init(frame: $0, seconds: 10) }, rendering: 5,
            done: 4)
        #expect(timing.inningFrames.first == 1...(timing.inningFrames[1].lowerBound - 1))
        #expect(timing.innings == [10, 10] + Array(repeating: nil, count: 7))
        #expect(timing.inning == 2)
        #expect(Timing(frames: FrameSet(1...8), times: [], rendering: 1, done: 0).innings.isEmpty)
        #expect(Timing(frames: nil, times: [], rendering: nil, done: nil).bars.isEmpty)
    }

    @Test("Until the render times are there, the strip doesn't say that there are none")
    @MainActor func timesOnTheirWay() {
        func strip(_ details: JobReport.Details?) -> TimingView {
            let job = pretendJob(7, "Shot", .finished) {
                ($0.framesDone, $0.framesTotal, $0.details) = (60, 240, details)
            }
            let timing = Timing(frames: details?.frames, times: [], rendering: nil, done: 60)
            return TimingView(job: job, timing: timing, picked: nil) { _ in }
        }
        #expect(strip(nil).words.isEmpty && strip(nil).part == 0.25, "how far it is, is known already")
        var details = JobReport.Details()
        details.frames = FrameSet(1...240)
        #expect(strip(details).words == "No frame times" && strip(details).part == 0.25)
    }

    @Test("A gap between readings is no line")
    func gaps() {
        let now = Date()
        func at(_ ago: Double, _ value: Double?) -> (at: Date, value: Double?) {
            (now.addingTimeInterval(-ago), value)
        }
        let found = Curve.stretches(
            [at(400, 5), at(300, 0), at(290, 50), at(200, 100), at(190, nil), at(180, 100), at(0, 200)],
            most: 100,
            now: now)
        #expect(found.map(\.count) == [2, 2, 1])
        #expect(found[0][0].x == 0 && found[2][0] == CGPoint(x: 1, y: 1))
    }
}
