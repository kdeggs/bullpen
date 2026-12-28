import BullpenCore
import BullpenMac
import BullpenPrograms
import Foundation
import Testing

@testable import BullpenProtocol
@testable import BullpenService

/// A whole service with a pretend Mac and pretend render programs, reached the way real clients reach it.
@Suite("Asking the service", .timeLimit(.minutes(1)))
struct DeskTests {
    private let home: BullpenHome
    private let store: Store
    private let mac = PretendMac()
    private let engine: Engine
    private let listener: Listener
    private let jobs = Shared([String: PretendJob]())
    private let me = Sender(name: "Claude Code", project: "/projects/one", session: "a")
    private let codex = Sender(name: "Codex", project: "/projects/one", session: "b")
    private let person = Sender(name: "You", isPerson: true)

    init() throws {
        home = BullpenHome(environment: ["BULLPEN_HOME": "/tmp/bullpen-\(UInt32.random(in: 0 ... .max))"])
        store = try Store(folder: home.folder)
        let workshop = try Workshop(home: home, store: store, environment: [:])
        let counter = Counter()
        engine = try Engine(store: store, mac: mac) { [jobs] job in
            let made = PretendJob(job.request.name, frames: 3, isHeld: true, counter: counter)
            jobs.withLock { $0[job.request.name] = made }
            return made
        }
        listener = try Listener(home.socket)
        let (engine, store, connections) = (engine, store, listener.connections)
        Task {
            for await connection in connections {
                let caller = connection.peer.flatMap { ProcessTable.identity(of: $0.process) }
                let desk = Desk(
                    engine: engine, store: store, workshop: workshop, station: MacStation(macmon: nil),
                    caller: caller)
                Task { await Desk.serve(connection, at: desk) }
            }
        }
    }

    private func close() async throws {
        for job in try store.queue() { try await engine.cancel(job.id) }
        listener.close()
        try? FileManager.default.removeItem(at: home.folder)
    }

    private func client() throws -> Client { try Client(path: home.socket) }

    private func add(_ name: String, from sender: Sender? = nil, _ change: (inout AddAsk) -> Void = { _ in })
        -> AddAsk
    {
        var ask = AddAsk(
            command: ["blender", "-b", "/projects/one/\(name).blend", "-a"], directory: "/projects/one",
            environment: ["PATH": "/bin"], sender: sender ?? me)
        ask.memoryBytes = 1 << 30
        ask.expectedSeconds = 7200
        change(&ask)
        return ask
    }

    private func running(_ name: String) async throws -> PretendJob {
        try await waitUntil("\(name) runs") { jobs.withLock { $0[name] } != nil }
        let job = jobs.withLock { $0[name]! }
        await job.frameBegins()
        return job
    }

    @Test("A job goes from added to finished, and everybody can see how")
    func wholeJob() async throws {
        let client = try client()
        let added = try await client.ask(add("opening") { $0.note = "Night version" })
        #expect(
            added.name == "opening" && added.submittedBy == "Claude Code" && added.note == "Night version")
        let waiting = try await client.ask(add("closing"))
        #expect(waiting.state == .waiting && waiting.reason == "Queued behind opening")
        let job = try await running("opening")
        var status = try await client.ask(StatusAsk())
        #expect(status.rendering.map(\.name) == ["opening"] && status.line.map(\.name) == ["closing"])
        for _ in 0..<3 { await job.finishFrame() }
        try await waitUntil("it finished") {
            try await client.ask(ShowAsk(job: added.job)).state == .finished
        }
        status = try await client.ask(StatusAsk())
        #expect(status.ended.map(\.name) == ["opening"])
        let log = try await client.ask(LogAsk(job: added.job)).lines
        #expect(log.map(\.text) == ["Added by Claude Code", "Started", "Completed"])
        #expect(
            try await client.ask(LogAsk(job: added.job, after: log[1].number)).lines.map(\.kind) == [
                "finished"
            ])
        try await close()
    }

    @Test("A person can change every job, and an agent only its own")
    func ownership() async throws {
        let client = try client()
        let job = try await client.ask(add("opening")).job
        let problem = await #expect(throws: Problem.self) {
            try await client.ask(ControlAsk(job: job, action: .cancel, sender: codex))
        }
        #expect(problem?.code == .needsApproval)
        #expect(
            problem?.message
                == "Job 1 belongs to Claude Code. Only they or the owner of this Mac can cancel it")
        #expect(try store.job(job)?.state == .rendering)
        // A new session of the same agent in the same project goes on with its own work.
        let later = Sender(name: me.name, project: me.project, session: "later")
        #expect(
            try await client.ask(NoteAsk(job: job, note: "Check frame 88", sender: later)).note
                == "Check frame 88")
        await #expect(throws: Problem.self) {
            try await client.ask(NoteAsk(job: job, note: "", sender: codex))
        }
        #expect(
            try await client.ask(ControlAsk(job: job, action: .cancel, sender: person)).state == .cancelled)
        try await close()
    }

    @Test("An agent can't go ahead of somebody else's job, and can sort its own")
    func goingAhead() async throws {
        let client = try client()
        let first = try await client.ask(add("opening")).job
        let second = try await client.ask(add("closing")).job
        #expect(
            try await client.ask(PriorityAsk(job: second, placement: .first, sender: me)).placement == .first)
        let other = try await client.ask(add("title", from: codex)).job
        for placement in [Placement.first, .byHand(.next)] {
            let problem = await #expect(throws: Problem.self) {
                try await client.ask(PriorityAsk(job: other, placement: placement, sender: codex))
            }
            #expect(problem?.code == .needsApproval)
            #expect(problem?.message.contains("belongs to Claude Code") == true)
            await #expect(throws: Problem.self) {
                try await client.ask(add("more", from: codex) { $0.placement = placement })
            }
        }
        #expect(try store.queue().count == 3, "a refused job isn't added")
        _ = try await client.ask(PriorityAsk(job: other, placement: .background, sender: codex))
        #expect(
            try await client.ask(PriorityAsk(job: other, placement: .first, sender: person)).placement
                == .first)
        await #expect(throws: Problem(.noSuchJob, "There is no job 99")) {
            try await client.ask(PriorityAsk(job: first, placement: .byHand(.after(JobID(99))), sender: me))
        }
        try await close()
    }

    @Test("What can't work is refused right away, with what to change")
    func refusals() async throws {
        let client = try client()
        func problem(_ ask: AddAsk) async -> String? {
            do {
                _ = try await client.ask(ask)
                return nil
            } catch { return (error as? Problem)?.message }
        }
        #expect(await problem(add("a") { $0.command = [] }) == "There is no command to run")
        #expect(await problem(add("a") { $0.folder = "frames" })?.contains("whole paths") == true)
        #expect(await problem(add("a") { $0.command = ["blender", "a.blend", "-f"] }) == "-f needs a value")
        #expect(
            await problem(
                add("a") {
                    $0.command = ["./export.sh"]
                    $0.frames = FrameSet([1])
                })?.contains("runs as one piece, so a frame range can't be used") == true)
        #expect(
            await problem(add("a") { $0.frameCommand = ["render", "{into}"] })?.contains("{frame}") == true)
        #expect(
            await problem(add("a") { $0.frameCommand = ["render", "{frame}", "{into}"] })?.contains(
                "which frames") == true)
        #expect(await problem(add("a") { $0.waitsFor = [JobID(7)] }) == "There is no job 7")
        #expect(try store.queue().isEmpty)

        let job = try await client.ask(add("opening")).job
        for (action, words) in [
            (ControlAsk.Action.approve, "opening has no test frames to approve"), (.cancel, nil),
            (.cancel, "opening has ended already"), (.pause, "opening has ended already"),
        ] {
            do {
                _ = try await client.ask(ControlAsk(job: job, action: action, sender: me))
                #expect(words == nil)
            } catch { #expect((error as? Problem)?.message == words) }
        }
        try await close()
    }

    @Test("Settings change the queue at once, and are kept")
    func settings() async throws {
        let client = try client()
        #expect(try await client.ask(SettingsAsk()).settings.count == Settings.keys.count)
        _ = try await client.ask(add("opening"))
        _ = try await client.ask(add("closing"))
        #expect(jobs.withLock { $0["closing"] } == nil)
        let answer = try await client.ask(SettingsAsk(name: "gpu-jobs", value: "2")).settings
        #expect(answer == [.init(name: "gpu-jobs", title: "GPU jobs at once", value: "2", text: "2")])
        _ = try await running("closing")
        #expect(try Settings(from: store).limits.graphicsJobs == 2)
        await #expect(throws: Problem(.badRequest, "gpu-jobs takes a number from 1 to 8")) {
            try await client.ask(SettingsAsk(name: "gpu-jobs", value: "none"))
        }
        try await close()
    }

    @Test("The Mac's own numbers are there, and what it lacks is left out")
    func thisMac() async throws {
        let client = try client()
        mac.state.withLock { $0.outside = ["Blender"] }
        let report = try await client.ask(MacAsk())
        #expect(report.memoryTotalBytes > 0 && report.memoryAvailableBytes <= report.memoryTotalBytes)
        #expect(report.system.hasPrefix("macOS "))
        #expect(report.rendering == [.init(name: "Blender")])
        #expect(report.gpuTemperature == nil && report.fans == nil, "nothing can read them here")
        try await close()
    }

    // MARK: Turns

    private func turn(_ name: String) -> TurnAsk {
        var ask = TurnAsk(command: ["./\(name).sh"], directory: "/", sender: me)
        ask.allowPauses = true
        ask.memoryBytes = 1 << 30
        return ask
    }

    @Test("A script waits for its turn, and another program can offer the pauses between its frames")
    func turns() async throws {
        let client = try client()
        let first = try await client.ask(turn("one"))
        #expect(first.name == "one.sh" && first.log == nil)
        #expect(try await client.ask(TurnWaitAsk(job: first.job)).mayRun)
        let second = try await self.client().ask(turn("two"))
        #expect(second.state == .cancelled || second.state == .waiting)
        // `bullpen checkpoint` runs inside the script, with a connection of its own.
        let inside = try self.client()
        #expect(try await inside.ask(TurnCheckpointAsk(job: first.job)).mayRun)
        let end = try await client.ask(TurnEndAsk(job: first.job, exitCode: 3))
        #expect(end.job == first.job)
        try await waitUntil("it is on record") { try store.job(first.job)?.state == .failed }
        #expect(try store.job(first.job)?.reason == "The script ended with code 3")
        await #expect(throws: Problem(.notPossibleNow, "The turn of one.sh is over")) {
            try await inside.ask(TurnCheckpointAsk(job: first.job))
        }
        try await close()
    }

    @Test("A turn ends with the terminal that asked for it")
    func closedTerminal() async throws {
        var client: Client? = try client()
        let job = try #require(try await client?.ask(turn("one"))).job
        #expect(try await client?.ask(TurnWaitAsk(job: job)).mayRun == true)
        client = nil
        try await waitUntil("it is over") { try store.job(job)?.state == .failed }
        #expect(try store.job(job)?.reason == "The terminal that ran it was closed")
        try await waitUntil("its place is free") { await !engine.isBusy }
        try await close()
    }

    @Test("A script hears that its turn was cancelled, whether it waits or runs", arguments: [true, false])
    func cancelledTurn(_ isRunning: Bool) async throws {
        let client = try client()
        if !isRunning { mac.state.withLock { $0.hold = .queuePaused } }
        let job = try await client.ask(turn("one")).job
        if isRunning { #expect(try await client.ask(TurnWaitAsk(job: job)).mayRun) }
        let listening = Task { try await client.ask(TurnCancelledAsk(job: job)).mayRun }
        let waiting = Task { try await client.ask(TurnWaitAsk(job: job)).mayRun }
        try await settle()
        _ = try await self.client().ask(ControlAsk(job: job, action: .cancel, sender: person))
        #expect(try await listening.value == false)
        #expect(try await waiting.value == isRunning)
        _ = try? await client.ask(TurnEndAsk(job: job, exitCode: 130))
        try await waitUntil("its place is free") { await !engine.isBusy }
        #expect(try store.job(job)?.state == .cancelled)
        try await close()
    }

    @Test(
        "Jobs get a name that says what they are, and count as GPU jobs unless they are known not to",
        arguments: [
            (["blender", "-b", "/a/Opening shot.blend", "-a"], "Opening shot", Workload.gpu),
            (["blender", "-b", "a.blend", "-a", "--", "--cycles-device", "CPU"], "a", .cpu),
            (["python3", "tools/render.py", "--fast"], "render.py", .gpu),
            (["/opt/homebrew/bin/ffmpeg", "-i", "a.mov", "b.mp4"], "ffmpeg", .cpu), (["./go"], "go", .gpu),
        ])
    func names(_ command: [String], _ name: String, _ workload: Workload) {
        #expect(Desk.name(for: command) == name)
        #expect(Desk.workload(of: command) == workload)
    }
}
