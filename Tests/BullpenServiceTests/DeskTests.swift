import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import CoreGraphics
import Darwin
import Foundation
import ImageIO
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
        try FileManager.default.removeItem(at: home.folder)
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
        #expect(status.rendering[0].timeLeft?.latestFinish != nil)
        #expect(
            status.finish?.latest == status.line[0].timeLeft?.latestFinish && status.finish?.latest != nil)
        #expect(status.finish?.unknownJobs == 0)
        _ = try await client.ask(PriorityAsk(job: waiting.job, placement: .byHand(.hold), sender: me))
        #expect(
            try await client.ask(StatusAsk()).finish?.unknownJobs == 1, "one on hold isn't left out silently")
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

    @Test("Jobs added at the same moment get folders of their own, and a command that names one keeps it")
    func usualFolders() async throws {
        let client = try client()
        let place = home.folder.appending(path: "Renders").path
        try await engine.set("frames-go-to", to: place)
        try await engine.set("folder-names", to: "name-version")
        let folders = try await withThrowingTaskGroup(of: String?.self) { group in
            for _ in 0..<12 {
                let (client, ask) = (try self.client(), add("shot"))
                group.addTask { try await client.ask(ask).folder }
            }
            return try await group.reduce(into: [String]()) { $0 += [$1].compactMap(\.self) }
        }
        #expect(Set(folders).count == 12 && folders.max() == "\(place)/shot_v012")
        let named = try await client.ask(
            add("shot") { $0.command = ["blender", "-b", "/a/shot.blend", "-o", "/final/####", "-f", "1"] })
        #expect(named.folder == nil, "Blender says where that is once the scene is open")
        let script = try await client.ask(
            add("shot") {
                $0.command = ["blender", "-b", "-P", "/a/make.py", "-a", "--", "/library/tree.blend"]
            })
        #expect(script.name == "make.py")
        // Counting from 1 again would be wrong while nobody knows what is there.
        try await engine.set("frames-go-to", to: "/Volumes/\(UUID().uuidString)/Renders")
        let problem = await #expect(throws: Problem.self) { try await client.ask(add("shot")) }
        #expect(problem?.message.contains("isn't connected, so the number of the next version") == true)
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
                == "opening belongs to Claude Code, so the owner of this Mac decides. Request 1 waits for approval"
        )
        #expect(problem?.request == 1)
        #expect(try store.job(job)?.state == .rendering)
        // A new session of the same agent in the same project goes on with its own work.
        let later = Sender(name: me.name, project: me.project, session: "later")
        #expect(
            try await client.ask(NoteAsk(job: job, note: "Check frame 88", sender: later)).note
                == "Check frame 88")
        // Whoever has read another note doesn't replace this one.
        for (seen, isSaved) in [("", false), ("Night version", false), ("Check frame 88", true)] {
            let ask = NoteAsk(job: job, note: "From \(seen)", sender: person, replaces: seen)
            if isSaved {
                #expect(try await client.ask(ask).note == "From Check frame 88")
            } else {
                let refusal = await #expect(throws: Problem.self) { try await client.ask(ask) }
                #expect(refusal?.code == .noteChanged)
            }
        }
        await #expect(throws: Problem.self) {
            try await client.ask(NoteAsk(job: job, note: "", sender: codex))
        }
        #expect(
            try await client.ask(ControlAsk(job: job, action: .cancel, sender: person)).state == .cancelled)
        try await close()
    }

    private func copies() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: home.images.path(percentEncoded: false))
    }

    @Test("A job shows the newest image that was named for it, and keeps the last 20")
    func images() async throws {
        let client = try client()
        let job = try await client.ask(add("opening")).job
        #expect(try await client.ask(ShowAsk(job: job)).image == nil)
        let first = try #require(try await client.ask(ImageAsk.pretend(job, from: me)).image)
        #expect(first.file == "/projects/one/look.png" && first.width == 3840 && first.height == 2160)
        #expect(first.bytes == 9_000_000 && first.modifiedAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(first.copyFile.hasPrefix(home.path + "/images/job-\(job)-"))
        #expect(FileManager.default.contents(atPath: first.copyFile) == tinyPNG)
        #expect(try await client.ask(StatusAsk()).rendering.first?.image == first)
        // A time that hasn't come yet would keep it for too long.
        let later = ImageAsk.pretend(job, from: me, at: Date() + 90 * 86400)
        #expect(try #require(try await client.ask(later).image).at <= Date() + 1)

        _ = try await client.ask(ControlAsk(job: job, action: .cancel, sender: me))
        let before = try await client.ask(HistoryAsk()).version
        for number in 1...20 {
            _ = try await client.ask(ImageAsk.pretend(job, file: "/look \(number).png", from: me))
        }
        let history = try await client.ask(HistoryAsk(since: before))
        #expect(history.jobs?.first?.image?.file == "/look 20.png", "also after the job has ended")
        let all = try #require(try await client.ask(ShowAsk(job: job)).details?.images)
        #expect(all.map(\.file) == (1...20).reversed().map { "/look \($0).png" })
        #expect(try copies().count == 20 && !FileManager.default.fileExists(atPath: first.copyFile))

        // They leave with their job.
        #expect(try await client.ask(RemoveAsk(job: job, sender: person)).jobs == 1)
        #expect(try copies().isEmpty)
        #expect(try await client.ask(ShowAsk(job: job)).image == nil)
        let problem = await #expect(throws: Problem.self) {
            try await client.ask(ImageAsk.pretend(job, from: me))
        }
        #expect(problem?.code == .notPossibleNow)
        try await close()
    }

    @Test("A list asks once for the images of all its jobs, and reads one for each")
    func imagesInLists() async throws {
        let client = try client()
        mac.state.withLock { $0.hold = .queuePaused }
        var jobs: [JobID] = []
        for number in 1...12 {
            let job = try await client.ask(add("shot \(number)")).job
            for image in 1...20 {
                try store.add(.pretend(job, file: "/\(number)-\(image).png"), type: "png", at: Date())
            }
            jobs.append(job)
        }
        let asked = Shared<[Int]>([])
        store.watchQuestions { sql, rows in
            if sql.contains("image") { asked.withLock { $0.append(rows) } }
        }
        func rows(_ work: () async throws -> [JobReport]) async throws -> [Int] {
            asked.withLock { $0 = [] }
            let images = try await work().map { $0.image?.file }
            #expect(images.count == 12 && images.allSatisfy { $0?.hasSuffix("-20.png") == true })
            return asked.withLock { $0 }
        }
        #expect(try await rows { try await client.ask(StatusAsk()).line } == [12])
        #expect(try await rows { try await client.ask(FindAsk(text: "shot")).jobs } == [12])
        for job in jobs { _ = try await client.ask(ControlAsk(job: job, action: .cancel, sender: me)) }
        #expect(try await rows { try await client.ask(HistoryAsk()).jobs ?? [] } == [12])
        // Without the copies, one more question finds what is left of them.
        try FileManager.default.removeItem(at: home.images)
        asked.withLock { $0 = [] }
        #expect(try await client.ask(HistoryAsk()).jobs?.allSatisfy { $0.image == nil } == true)
        #expect(asked.withLock { $0.count } == 2)
        try await close()
    }

    @Test("Whoever may change a job may name its image, and so may the script of the job itself")
    func rightsToImages() async throws {
        let client = try client()
        let job = try await client.ask(add("opening")).job
        let problem = await #expect(throws: Problem.self) {
            try await client.ask(ImageAsk.pretend(job, from: codex))
        }
        #expect(problem?.code == .needsApproval)
        #expect(try store.images(of: job).isEmpty)
        #expect(try await client.ask(ImageAsk.pretend(job, from: person)).image != nil)
        let missing = await #expect(throws: Problem.self) {
            try await client.ask(ImageAsk.pretend(JobID(99), from: me))
        }
        #expect(missing?.code == .noSuchJob)
        // This program holds the turn, whatever it calls itself.
        var ask = TurnAsk(command: ["./look.sh"], directory: "/projects/one", sender: me)
        (ask.workload, ask.memoryBytes) = (.cpu, 1 << 20)
        let turn = try await client.ask(ask).job
        #expect(try await client.ask(ImageAsk.pretend(turn, from: codex)).image != nil)
        _ = try await client.ask(TurnEndAsk(job: turn, exitCode: 0))
        await #expect(throws: Problem.self) { try await client.ask(ImageAsk.pretend(turn, from: codex)) }
        try await close()
    }

    @Test("Only a small and whole image is kept, and a client can't say where")
    func imageLimits() async throws {
        func picture(_ width: Int, _ type: String) throws -> Data {
            let context = try #require(
                CGContext(
                    data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let data = NSMutableData()
            let file = try #require(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
            CGImageDestinationAddImage(file, try #require(context.makeImage()), nil)
            #expect(CGImageDestinationFinalize(file))
            return data as Data
        }
        let client = try client()
        let job = try await client.ask(add("opening")).job
        let good = try picture(1600, "public.jpeg")
        #expect(
            try await client.ask(ImageAsk.pretend(job, copy: good, from: me)).image?.copyFile.hasSuffix(
                ".jpg")
                == true)
        var padded = good
        padded.append(Data(count: ImageAsk.mostBytes))
        for copy in [
            Data(), Data("#!/bin/sh".utf8), try picture(1601, "public.jpeg"), try picture(8, "public.tiff"),
            good.prefix(good.count / 2), padded,
        ] {
            let problem = await #expect(throws: Problem.self) {
                try await client.ask(ImageAsk.pretend(job, copy: copy, from: me))
            }
            #expect(problem?.code == .badRequest, "\(copy)")
        }
        for file in ["look.png", "../look.png", "", "/" + String(repeating: "x", count: 5000)] {
            await #expect(throws: Problem.self) {
                try await client.ask(ImageAsk.pretend(job, file: file, from: me))
            }
        }
        #expect(try copies().count == 1)
        try await close()
    }

    @Test("Tests of the same thing have the same name in the same project, whoever submitted them")
    func series() async throws {
        let client = try client()
        mac.state.withLock { $0.hold = .queuePaused }
        func job(
            _ name: String, _ sender: Sender, in folder: String = "/projects/one", frames: Int? = nil,
            rendered: Int = 0, named: Bool = true
        ) async throws -> JobID {
            var ask = add("shot", from: sender)
            (ask.name, ask.directory, ask.folder) = (name, folder, "/out")
            ask.frames = frames.map { FrameSet(1...$0) }
            let id = try await client.ask(ask).job
            for frame in 0..<rendered {
                try store.record(
                    FrameRecord(
                        job: id, frame: frame + 1, state: .done, files: ["\(frame + 1).png"], attempts: 1,
                        at: Date()))
            }
            if named { _ = try await client.ask(ImageAsk.pretend(id, from: person)) }
            return id
        }
        func series(_ job: JobID) async throws -> [JobID] {
            try await client.ask(SeriesAsk(job: job)).jobs.map(\.job)
        }
        let later = Sender(name: me.name, project: me.project, session: "later")
        let first = try await job("Look test", me)
        let second = try await job("look TEST", later)
        let still = try await job("Look test", me, frames: 1, rendered: 1, named: false)
        let empty = try await job("Look test", me, named: false)
        _ = try await job("Look test", me, frames: 5, rendered: 1, named: false)
        _ = try await job("Look test", me, frames: 5, rendered: 2, named: false)
        _ = try await job("Another test", me)
        let others = try await job("Look test", codex)
        _ = try await job("Look test", Sender(name: me.name, project: "/projects/two"))
        #expect(try await series(first) == [others, still, second, first])
        #expect(try await series(empty) == [others, still, second, first], "its own image may still come")
        #expect(try await client.ask(SeriesAsk(job: first)).jobs.last?.image != nil)

        // The owner of the Mac goes on with the same image, also from the app, which has no project.
        let mine = try await job("Look test", person)
        _ = try await job("Look test", person, in: "/projects/three")
        #expect(try await series(mine) == [mine, others, still, second, first])
        var ask = add("Look test", from: person)
        (ask.directory, ask.like) = ("/projects/one/scenes", others)
        let again = try await client.ask(ask).job
        _ = try await client.ask(ImageAsk.pretend(again, from: person))
        ask.like = again
        let third = try await client.ask(ask).job
        _ = try await client.ask(ImageAsk.pretend(third, from: person))
        #expect(
            try await series(first).prefix(2) == [third, again],
            "added again from a folder inside the project")
        #expect(try store.job(third)?.request.like == again)

        _ = try await client.ask(ControlAsk(job: second, action: .cancel, sender: me))
        _ = try await client.ask(RemoveAsk(job: second, sender: person))
        #expect(try await series(first) == [third, again, mine, others, still, first])
        // More than anybody looks through.
        for _ in 0..<200 {
            try store.add(
                .pretend(try store.add(store.job(first)!.request, at: Date()).id), type: "png", at: Date())
        }
        let all = try await series(first)
        #expect(all.count == 200 && !all.contains(first) && all == all.sorted(by: >))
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
            // A new job is there already, in its usual place, and only the place ahead waits.
            let more = try await client.ask(add("more", from: codex) { $0.placement = placement })
            #expect(more.request != nil && more.placement == nil)
            try await engine.cancel(more.job)
        }
        // The first one renders. Right behind it is ahead of the second one.
        await #expect(throws: Problem.self) {
            try await client.ask(PriorityAsk(job: other, placement: .byHand(.after(first)), sender: codex))
        }
        #expect(
            try await client.ask(PriorityAsk(job: other, placement: .byHand(.after(second)), sender: codex))
                .placement != nil)
        _ = try await client.ask(PriorityAsk(job: other, placement: .background, sender: codex))
        #expect(
            try await client.ask(PriorityAsk(job: other, placement: .first, sender: person)).placement
                == .first)
        await #expect(throws: Problem(.noSuchJob, "There is no job 99")) {
            try await client.ask(PriorityAsk(job: first, placement: .byHand(.after(JobID(99))), sender: me))
        }
        try await close()
    }

    @Test("A request changes nothing until the owner allows it, and then exactly that, once")
    func requests() async throws {
        let client = try client()
        let first = try await client.ask(add("opening") { $0.frames = FrameSet(1...240) }).job
        let frames = try await running("opening")
        let card = try await client.ask(add("title", from: codex)).job
        func ask(_ placement: Placement, why: String? = nil) async throws -> Int {
            let problem = await #expect(throws: Problem.self) {
                try await client.ask(PriorityAsk(job: card, placement: placement, sender: codex, why: why))
            }
            return try #require(problem?.request)
        }
        func answer(_ request: Int, _ allows: Bool, as sender: Sender? = nil) async throws -> ChangeRequest {
            try await client.ask(AnswerRequestAsk(request: request, allows: allows, sender: sender ?? person))
        }
        let request = try await ask(.first)
        #expect(try await ask(.first, why: "The noon review needs it") == request, "asked twice, it is one")
        #expect(try store.job(card)?.placement == .automatic)
        let open = try #require(try await client.ask(StatusAsk()).requests)
        #expect(open.map(\.id) == [request] && open[0].why == "The noon review needs it")
        // The opening takes 2 hours and so does the title, each by the word of whoever added it.
        let effect = try #require(try await client.ask(RequestsAsk()).open.first?.effect)
        #expect(effect.pauses == first)
        try #require(effect.changes.map(\.job) == [card, first])
        let (title, opening) = (effect.changes[0], effect.changes[1])
        let (titleNow, titleThen) = (try #require(title.finishNow), try #require(title.finishThen))
        let (openingNow, openingThen) = (try #require(opening.finishNow), try #require(opening.finishThen))
        #expect(titleThen.latest < titleNow.latest && openingThen.latest > openingNow.latest)
        #expect(
            open[0].requestedBy == "Codex" && open[0].ownedBy == nil
                && Reading.question(open[0]) == "Start title first, ahead of opening?")
        for agent in [codex, me] {
            await #expect(throws: Problem(.needsApproval, "Only the owner of this Mac can answer a request"))
            {
                _ = try await answer(request, true, as: agent)
            }
        }

        #expect(try await answer(request, true).state == .allowed)
        #expect(try store.job(card)?.placement == .first)
        #expect(try store.job(card)?.findings.isPlacedByOwner == true)
        await #expect(throws: Problem(.notPossibleNow, "Request 1 was allowed already")) {
            _ = try await answer(request, false)
        }
        #expect(try await client.ask(StatusAsk()).requests == nil)
        // It covers that one request. The next one needs an answer of its own.
        try await engine.place(card, .automatic)
        let again = try await ask(.first)
        #expect(again != request)
        #expect(try await answer(again, false).state == .declined)
        #expect(try store.job(card)?.placement == .automatic)
        #expect(try await client.ask(RequestsAsk()).answered.map(\.id) == [again, request])
        #expect(
            try store.events(of: card).map(\.text).filter { $0.hasPrefix("Request 1") } == [
                "Request 1 by Codex: Start title first, ahead of opening?", "Request 1 was allowed",
            ])
        for _ in 0..<3 { await frames.finishFrame() }
        _ = first
        try await close()
    }

    @Test("A request ends with its job, and one that can't be done right now stays open")
    func requestsThatEnd() async throws {
        let client = try client()
        let job = try await client.ask(
            add("opening") { ($0.command, $0.name) = (["./export.sh"], "opening") }
        ).job
        let frames = try await running("opening")
        func ask(_ action: ControlAsk.Action, by sender: Sender) async throws -> Problem? {
            await #expect(throws: Problem.self) {
                try await client.ask(ControlAsk(job: job, action: action, sender: sender))
            }
        }
        let pause = try #require(try await ask(.pause, by: codex)?.request)
        // What makes no sense is refused right away.
        #expect(try await ask(.approve, by: codex)?.code == .notPossibleNow)
        let problem = await #expect(throws: Problem.self) {
            try await client.ask(AnswerRequestAsk(request: pause, allows: true, sender: person))
        }
        #expect(problem?.message.contains("can't pause") == true)
        #expect(try await client.ask(RequestsAsk()).open.map(\.id) == [pause], "it isn't lost")
        let cancel = try #require(try await ask(.cancel, by: codex)?.request)
        for _ in 0..<3 { await frames.finishFrame() }
        try await waitUntil("it ends") { try store.job(job)?.state.hasEnded == true }
        let after = try await client.ask(RequestsAsk())
        #expect(after.open.isEmpty && after.answered.map(\.state) == [.expired, .expired])
        await #expect(
            throws: Problem(
                .notPossibleNow,
                "Request \(cancel) is over, because a job it was about has started, continued or ended")
        ) {
            _ = try await client.ask(AnswerRequestAsk(request: cancel, allows: true, sender: person))
        }
        try await close()
    }

    @Test("Whoever cancels a job can say why, and the test frames are named with their files")
    func review() async throws {
        let client = try client()
        let ask = add("opening") {
            ($0.folder, $0.frames, $0.testFrames) = ("/out", FrameSet(1...240), FrameSet([1, 120]))
            $0.placement = .byHand(.hold)
        }
        let job = try await client.ask(ask).job
        for frame in [120, 1, 2] {
            try store.record(
                FrameRecord(
                    job: job, frame: frame, state: .done, files: ["\(frame).png"], seconds: 9, attempts: 1,
                    at: Date()))
        }
        #expect(try await client.ask(ShowAsk(job: job)).details?.testResults == nil, "nobody has to look yet")
        try store.change(job) { $0.state = .needsApproval }
        let results = try #require(try await client.ask(ShowAsk(job: job)).details?.testResults)
        #expect(results.map(\.frame) == [1, 120] && results.map(\.file) == ["/out/1.png", "/out/120.png"])
        // Nobody may think that they have seen a test frame that was never rendered.
        #expect(try await client.ask(ShowAsk(job: job)).reason == "The test frames are ready")
        try store.record(
            FrameRecord(job: job, frame: 120, state: .failed, files: [], attempts: 4, reason: "x", at: Date())
        )
        let half = try await client.ask(ShowAsk(job: job))
        #expect(half.reason == "Some test frames are ready, but frame 120 failed")
        #expect(Reading.failedTests(half) == FrameSet([120]) && half.details?.testResults?.count == 1)
        #expect(Reading.framesLeft(half) == 238, "all but the test frames, also the one that failed")
        let why = "Changes requested: The moon is too bright"
        let ended = try await client.ask(ControlAsk(job: job, action: .cancel, sender: person, why: why))
        #expect(ended.state == .cancelled && ended.reason == why)
        #expect(try await client.ask(LogAsk(job: job)).lines.last?.text == "Cancelled. \(why)")
        try await close()
    }

    @Test("Nobody can bury the owner in requests")
    func floodOfRequests() async throws {
        let client = try client()
        let first = try await client.ask(add("opening") { $0.placement = .byHand(.hold) }).job
        var last: Problem?
        for number in 0..<25 {
            let job = try await client.ask(add("\(number)") { $0.placement = .byHand(.hold) }).job
            last = await #expect(throws: Problem.self) {
                try await client.ask(ControlAsk(job: job, action: .cancel, sender: codex))
            }
        }
        #expect(last?.message == "20 of your requests wait for an answer already")
        let long = String(repeating: "x", count: 1001)
        let refused = await #expect(throws: Problem.self) {
            try await client.ask(
                ControlAsk(job: first, action: .cancel, sender: Sender(name: "Script"), why: long))
        }
        #expect(refused?.code == .badRequest)
        // A refusal changes nothing. A job that is there anyway would be added twice by whoever tries again.
        let jobs = try store.everyJob().count
        for (sender, why) in [(codex, nil), (Sender(name: "Script"), long)] {
            await #expect(throws: Problem.self) {
                try await client.ask(
                    add("more", from: sender) { ($0.placement, $0.why) = (.byHand(.next), why) })
            }
        }
        #expect(try store.everyJob().count == jobs)
        // Also from a sender that says no more than its name.
        let script = Sender(name: "Script")
        var numbers: [Int?] = []
        for _ in 0..<3 {
            let problem = await #expect(throws: Problem.self) {
                try await client.ask(ControlAsk(job: first, action: .cancel, sender: script))
            }
            numbers.append(problem?.request)
        }
        #expect(Set(numbers).count == 1 && numbers[0] != nil)
        try await close()
    }

    @Test("A request ends with the jobs that its question names, so an answer never does something else")
    func requestsAboutOthers() async throws {
        let client = try client()
        let first = try await client.ask(add("opening")).job
        _ = try await client.ask(add("closing"))
        let own = try await client.ask(add("own", from: codex)).job
        let mine = try await client.ask(add("mine")).job
        let title = try await client.ask(add("title", from: codex)).job
        func ask(_ placement: Placement) async throws -> Int {
            let problem = await #expect(throws: Problem.self) {
                try await client.ask(PriorityAsk(job: title, placement: placement, sender: codex))
            }
            return try #require(problem?.request)
        }
        let (top, behind) = (try await ask(.first), try await ask(.byHand(.after(own))))
        let questions = try #require(try await client.ask(StatusAsk()).requests).map(Reading.question)
        #expect(
            questions == [
                "Start title first, ahead of opening?", "Move title right behind own, ahead of mine?",
            ])
        _ = try await client.ask(ControlAsk(job: first, action: .cancel, sender: person))
        _ = try await client.ask(ControlAsk(job: own, action: .cancel, sender: codex))
        _ = mine
        for request in [top, behind] {
            await #expect(throws: Problem.self) {
                try await client.ask(AnswerRequestAsk(request: request, allows: true, sender: person))
            }
        }
        #expect(try store.job(title)?.placement == .automatic)
        try await close()
    }

    @Test("A request is about one run. It doesn't reach the next one")
    func requestsAndRuns() async throws {
        let client = try client()
        let job = try await client.ask(add("opening") { $0.placement = .byHand(.hold) }).job
        func ask(_ action: ControlAsk.Action) async throws {
            await #expect(throws: Problem.self) {
                try await client.ask(ControlAsk(job: job, action: action, sender: codex))
            }
        }
        func open() async throws -> [String] {
            try await client.ask(RequestsAsk()).open.map(\.kind.rawValue)
        }
        try await ask(.cancel)
        _ = try await client.ask(ControlAsk(job: job, action: .cancel, sender: me))
        // What isn't paused needs nobody to decide.
        let running = try await client.ask(add("closing")).job
        let nothing = await #expect(throws: Problem.self) {
            try await client.ask(ControlAsk(job: running, action: .resume, sender: codex))
        }
        #expect(nothing?.message == "closing isn't paused" && nothing?.request == nil)
        // A completed job renders nothing by itself, and names the command that does.
        let output = URL(filePath: home.path).appending(path: "output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data().write(to: output.appending(path: "2.png"))
        var request = try #require(try store.job(running)).request
        request.name = "done"
        let done = try store.add(request, at: Date())
        for frame in 1...3 {
            try store.record(
                FrameRecord(
                    job: done.id, frame: frame, state: .done, files: ["\(frame).png"], attempts: 1, at: Date()
                ))
        }
        try store.change(done.id) {
            ($0.state, $0.endedAt, $0.findings.folder) = (.finished, Date(), output.path)
        }
        func refusal() async throws -> String? {
            await #expect(throws: Problem.self) {
                try await client.ask(ControlAsk(job: done.id, action: .resume, sender: me))
            }?.message
        }
        #expect(
            try await refusal()
                == "done is completed, and frames 1,3 aren't in the output folder any more. To render them again:  bullpen rerender \(done.id) 1,3"
        )
        try FileManager.default.removeItem(at: output)
        #expect(
            try await refusal()
                == "done is completed. To render some of its frames again:  bullpen rerender \(done.id) <frames>",
            "the drive may not be connected")
        try store.record(
            FrameRecord(job: done.id, frame: 2, state: .done, files: [], attempts: 1, at: Date()))
        #expect(
            try await refusal()?.contains("frame 2 isn't in the output folder") == true, "it is in the Trash")
        // Frames that failed for good get another try, so there is something to decide.
        try store.record(
            FrameRecord(job: running, frame: 1, state: .failed, files: [], attempts: 4, at: Date()))
        let again = await #expect(throws: Problem.self) {
            try await client.ask(ControlAsk(job: running, action: .resume, sender: codex))
        }
        #expect(again?.request != nil)
        _ = try await client.ask(ControlAsk(job: running, action: .cancel, sender: me))
        try await ask(.resume)
        // Nobody looked in between.
        #expect(try store.openRequests().map(\.kind.rawValue) == ["resume"])
        _ = try await client.ask(ControlAsk(job: job, action: .resume, sender: me))
        #expect(try await open().isEmpty)
        try await ask(.cancel)
        let cancel = try #require(try await client.ask(RequestsAsk()).open.first).id
        #expect(
            try await client.ask(AnswerRequestAsk(request: cancel, allows: true, sender: person)).state
                == .allowed, "it ends the job, and stays an answer")
        let ended = await #expect(throws: Problem.self) {
            try await client.ask(PriorityAsk(job: job, placement: .first, sender: codex))
        }
        #expect(ended?.code == .notPossibleNow && ended?.request == nil)
        try await close()
    }

    @Test("A request that has come true, or can't any more, is over")
    func requestsThatAreOver() async throws {
        let client = try client()
        let job = try await client.ask(add("opening") { $0.placement = .byHand(.hold) }).job
        func ask(_ action: ControlAsk.Action) async throws {
            await #expect(throws: Problem.self) {
                try await client.ask(ControlAsk(job: job, action: action, sender: codex))
            }
        }
        func open() throws -> [String] { try store.openRequests().map(\.kind.rawValue) }
        try await ask(.pause)
        try await ask(.resume)
        _ = try await client.ask(ControlAsk(job: job, action: .pause, sender: me))
        #expect(try open() == ["resume"], "it is paused already")
        #expect(try await client.ask(RequestsAsk()).open.first?.ownedBy == me.name, "whose job it is")
        // Resuming a paused job isn't starting a cancelled one again.
        _ = try await client.ask(ControlAsk(job: job, action: .cancel, sender: person))
        #expect(try open().isEmpty)
        for name in ["closing", "mine"] { _ = try await client.ask(add(name)) }
        let title = try await client.ask(add("title", from: codex)).job
        for placement in [Placement.first, .byHand(.next)] {
            await #expect(throws: Problem.self) {
                try await client.ask(PriorityAsk(job: title, placement: placement, sender: codex))
            }
        }
        _ = try await client.ask(PriorityAsk(job: title, placement: .first, sender: person))
        #expect(try store.openRequests().map(\.placement) == [.byHand(.next)])
        try await close()
    }

    @Test("An allowed place is for the early frames, and a request for it ends with them")
    func requestForEarlyFrames() async throws {
        let client = try client()
        for name in ["rendering", "closing"] { _ = try await client.ask(add(name)) }
        func title(_ name: String) async throws -> (JobID, Int) {
            let job = try await client.ask(
                add(name, from: codex) {
                    ($0.frames, $0.firstFrames, $0.restInBackground) = (FrameSet(1...20), FrameSet([1]), true)
                    $0.placement = .byHand(.next)
                })
            return (job.job, try #require(job.request))
        }
        let (one, first) = try await title("one")
        let (two, second) = try await title("two")
        // In the background already, only the option changes.
        let (three, third) = try await title("three")
        _ = try await client.ask(PriorityAsk(job: three, placement: .background, sender: codex))
        _ = try await client.ask(AnswerRequestAsk(request: first, allows: true, sender: person))
        #expect(try store.job(one)?.placement == .byHand(.next))
        for job in [one, two, three] {
            try store.record(
                FrameRecord(job: job, frame: 1, state: .done, files: [], seconds: 5, attempts: 1, at: Date()))
        }
        await engine.decide()
        #expect(try store.job(one)?.placement == .background && store.job(two)?.placement == .background)
        #expect(try store.request(second)?.state == .expired && store.request(third)?.state == .expired)
        try await close()
    }

    @Test("Behind a job that has ended is the top of the queue, and the question says so")
    func behindTheEnded() async throws {
        let client = try client()
        _ = try await client.ask(add("rendering"))
        _ = try await client.ask(add("closing"))
        let own = try await client.ask(add("own", from: codex)).job
        let title = try await client.ask(add("title", from: codex)).job
        _ = try await client.ask(ControlAsk(job: own, action: .cancel, sender: codex))
        await #expect(throws: Problem.self) {
            try await client.ask(PriorityAsk(job: title, placement: .byHand(.after(own)), sender: codex))
        }
        let more = try await client.ask(add("more", from: codex) { $0.placement = .byHand(.after(own)) })
        #expect(more.request != nil)
        let mine = try await client.ask(add("mine")).job
        await #expect(throws: Problem.self) {
            try await client.ask(PriorityAsk(job: mine, placement: .byHand(.next), sender: codex))
        }
        #expect(
            try #require(try await client.ask(StatusAsk()).requests).map(Reading.question) == [
                "Move title to the top of the queue, ahead of closing?",
                "Move more to the top of the queue, ahead of closing?",
                "Move mine to the top of the queue, ahead of closing?",
            ])
        try await close()
    }

    @Test("Two answers at the same moment, from two clients, give one result", .timeLimit(.minutes(1)))
    func twoAnswers() async throws {
        let (one, two) = (try client(), try client())
        for round in 0..<20 {
            let job = try await one.ask(add("\(round)") { $0.placement = .byHand(.hold) }).job
            let problem = await #expect(throws: Problem.self) {
                try await one.ask(PriorityAsk(job: job, placement: .background, sender: codex))
            }
            let request = try #require(problem?.request)
            async let allowed = try? one.ask(AnswerRequestAsk(request: request, allows: true, sender: person))
            async let declined = try? two.ask(
                AnswerRequestAsk(request: request, allows: false, sender: person))
            let answers = await [allowed, declined].compactMap(\.self)
            #expect(answers.count == 1)
            let isMoved = try store.job(job)?.placement == .background
            #expect(try store.request(request)?.state == (isMoved ? .allowed : .declined))
        }
        try await close()
    }

    @Test("Presets are saved, replaced and deleted by name, whatever its capitals")
    func presets() async throws {
        let client = try client()
        var options = JobOptions()
        options.frames = "1-240"
        #expect(try await client.ask(PresetsAsk()).presets.isEmpty)
        _ = try await client.ask(PresetsAsk(preset: "Été", options: options))
        #expect(try await client.ask(PresetsAsk(preset: "été")).presets.isEmpty)
        options.every = 1
        await #expect(throws: Problem.self) {
            _ = try await client.ask(PresetsAsk(preset: "every one", options: options))
        }
        options.every = nil
        _ = try await client.ask(PresetsAsk(preset: " Final ", options: options))
        options.every = 10
        let saved = try await client.ask(PresetsAsk(preset: "final", options: options)).presets
        #expect(saved == [Preset(name: "final", options: options)])
        for name in ["", String(repeating: "x", count: 101), "a\nb"] {
            await #expect(throws: Problem.self) {
                _ = try await client.ask(PresetsAsk(preset: name, options: options))
            }
        }
        await #expect(throws: Problem.self) {
            _ = try await client.ask(PresetsAsk(preset: "empty", options: JobOptions()))
        }
        await #expect(throws: Problem(.badRequest, "There is no preset \"other\"")) {
            _ = try await client.ask(PresetsAsk(preset: "other"))
        }
        #expect(try await client.ask(PresetsAsk(preset: "FINAL")).presets.isEmpty)
        try await close()
    }

    @Test("Only the owner adds and removes plug-ins, and one that is needed stays")
    func plugins() async throws {
        let client = try client()
        let mine = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: mine) }
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        func write(_ version: String) throws {
            try Data(
                #"{"format": 1, "name": "Sample", "version": "\#(version)", "programs": ["sampler"], "driver": ["true"], "gpu": false}"#
                    .utf8
            ).write(to: mine.appending(path: "plugin.json"))
        }
        func problem(_ ask: some Ask) async -> Problem? {
            do {
                _ = try await client.ask(ask)
                return nil
            } catch { return error as? Problem }
        }
        func sampler(_ name: String) -> AddAsk {
            add(name) { ($0.name, $0.command, $0.frames) = (name, ["Sampler", "x.json"], FrameSet(1...9)) }
        }
        try write("1.0")
        #expect(await problem(sampler("early"))?.message.contains("runs as one command") == true)
        for sender in [nil, me, Sender(name: "Script")] {
            let refused = await problem(PluginsAsk(add: mine.path, sender: sender))
            #expect(
                refused?.code == .needsApproval && refused?.message.contains("only they can add it") == true)
        }
        #expect(try await client.ask(PluginsAsk(add: mine.path, onlyLooks: true)).plugin?.version == "1.0")
        #expect(try await client.ask(PluginsAsk()).plugins.isEmpty, "it only looked")
        let added = try await client.ask(PluginsAsk(add: mine.path, sender: person))
        #expect(added.plugin?.programs == ["sampler"] && added.plugins == [added.plugin])

        // Everything that needs single frames can be used, and the plug-in says that the GPU is free.
        var full = sampler("shot")
        (full.testFrames, full.everyNth) = (FrameSet([5]), 3)
        #expect(try await client.ask(PreviewAsk(job: full)).name == "shot")
        let job = try await client.ask(full)
        #expect(job.workload == .cpu && job.framesTotal == 9)
        #expect(try store.job(job.job)?.isWhole == false)
        let turn = try await client.ask(TurnAsk(command: ["sampler"], directory: "/", sender: me))
        #expect(turn.workload == .cpu)
        (full.name, full.workload) = ("held", .gpu)
        full.placement = .byHand(.hold)
        let held = try await client.ask(full)
        #expect(held.workload == .gpu, "the job says so itself")
        _ = try await running("shot")

        try write("2.0")
        let looked = try await client.ask(PluginsAsk(add: mine.path, onlyLooks: true))
        #expect(looked.plugin?.version == "2.0" && looked.replaced?.version == "1.0")
        #expect(
            await problem(PluginsAsk(add: mine.path, sender: person))?.message.contains("--replace") == true)
        let replacing = PluginsAsk(add: mine.path, replaces: true, sender: person)
        #expect(await problem(replacing)?.message.contains("shot renders with Sample 1.0 right now") == true)
        #expect(await problem(PluginsAsk(remove: "sample", sender: me))?.code == .needsApproval)
        #expect(
            await problem(PluginsAsk(remove: "sample", sender: person))?.message.hasPrefix(
                "Jobs \(job.job), \(held.job) still need Sample.") == true)

        _ = try await client.ask(ControlAsk(job: job.job, action: .cancel, sender: person))
        try await waitUntil("it is gone") { await !engine.withPrograms().contains(job.job) }
        #expect(
            try await client.ask(replacing).plugins.map(\.version) == ["2.0"], "a job that waits is no reason"
        )
        _ = try await client.ask(ControlAsk(job: held.job, action: .cancel, sender: person))
        #expect(try await client.ask(PluginsAsk(remove: "sample", sender: person)).plugins.isEmpty)
        #expect(await problem(PluginsAsk(remove: "sample", sender: person))?.code == .badRequest)
        #expect(await problem(PluginsAsk(add: "/a", remove: "b", sender: person))?.code == .badRequest)
        #expect(try store.job(job.job)?.isWhole == false, "its frames can still render again")
        try await close()
    }

    @Test("Jobs are found by every word, and a frame by its number, also long after they ended")
    func find() async throws {
        let client = try client()
        let opening = try await client.ask(
            add("opening") { ($0.frames, $0.folder) = (FrameSet(1...3), "/films/One") }
        )
        .job
        try store.record(
            FrameRecord(job: opening, frame: 1, state: .done, files: ["0001.png"], attempts: 1, at: Date()))
        let title = try await client.ask(add("title", from: codex)).job
        func find(_ text: String) async throws -> ([JobID], [Int]) {
            let found = try await client.ask(FindAsk(text: text))
            return (found.jobs.map(\.job), found.frames.map(\.frame.frame))
        }
        // Job 1, and frame 1 of every job that has it.
        for (text, jobs, numbers) in [
            ("OPEN", [opening], []), ("codex", [title], []), ("codex open", [], []),
            ("films/one", [opening], []), ("opening.blend", [opening], []),
            ("1", [opening], [1]), ("title 1", [], []), ("opening 1", [opening], [1]), ("opening 2", [], []),
            ("  ", [], []),
        ] as [(String, [JobID], [Int])] {
            #expect(try await find(text) == (jobs, numbers), "\(text)")
        }
        _ = try await client.ask(ControlAsk(job: opening, action: .cancel, sender: person))
        #expect(try await find("opening") == ([opening], []))
        // Many newer ones without that frame don't hide it.
        let request = try #require(try store.job(opening)).request
        for _ in 0..<35 { _ = try store.add(request, at: Date()) }
        let one = try await find("opening 1").1
        let any = try await find("1").1
        #expect(one == [1] && any == [1])
        #expect(try await client.ask(FindAsk(text: "opening")).isCut == true)
        try await close()
    }

    @Test("The history has every job that ended, the newest first, and filters go together")
    func history() async throws {
        let client = try client()
        var jobs: [JobID] = []
        for (name, sender) in [("opening", me), ("title", codex), ("closing", codex), ("running", me)] {
            jobs.append(try await client.ask(add(name, from: sender)).job)
        }
        let begin = Date(timeIntervalSince1970: 1_800_000_000)
        for (place, state) in [JobRecord.State.finished, .failed, .finished].enumerated() {
            try store.change(jobs[place]) {
                ($0.state, $0.endedAt) = (state, begin.addingTimeInterval(Double(place) * 60))
            }
        }
        func names(_ ask: HistoryAsk) async throws -> [String] {
            try await client.ask(ask).jobs?.map(\.name) ?? []
        }
        #expect(try await names(HistoryAsk()) == ["closing", "title", "opening"], "not the one that goes on")
        #expect(try await names(HistoryAsk(state: .finished)) == ["closing", "opening"])
        #expect(try await names(HistoryAsk(submittedBy: codex.name)) == ["closing", "title"])
        #expect(try await names(HistoryAsk(state: .finished, submittedBy: codex.name)) == ["closing"])
        #expect(try await names(HistoryAsk(text: "OPEN blend")) == ["opening"])
        let one = try await client.ask(HistoryAsk(limit: 1))
        #expect(one.jobs?.map(\.name) == ["closing"] && one.count == 3)
        // The same question again costs nothing until something changes.
        #expect(try await client.ask(HistoryAsk(limit: 1, since: one.version)).jobs == nil)
        try store.change(jobs[3]) { $0.request.note = "goes on" }
        #expect(try await client.ask(HistoryAsk(limit: 1, since: one.version)).jobs == nil)
        try store.change(jobs[0]) { $0.request.note = "ended long ago" }
        #expect(try await client.ask(HistoryAsk(limit: 1, since: one.version)).jobs?.count == 1)
        // Frames that went to the Trash are no newest frame any more.
        let now = store.historyVersion
        try store.forgetFiles(
            of: FrameRecord(job: jobs[0], frame: 1, state: .done, files: ["1.png"], attempts: 1, at: Date()))
        #expect(store.historyVersion != now)
        #expect(one.submitters == [codex.name, me.name], "the busiest first, whatever is shown")
        for wrong in [HistoryAsk(state: .rendering), HistoryAsk(limit: 0), HistoryAsk(limit: 1001)] {
            await #expect(throws: Problem.self) { try await client.ask(wrong) }
        }
        try await close()
    }

    @Test("A removed job is on no list, keeps what it knows, and comes back when it renders again")
    func removing() async throws {
        let client = try client()
        let opening = try await client.ask(add("opening") { $0.frames = FrameSet(1...3) }).job
        let title = try await client.ask(add("title", from: codex)).job
        try store.record(
            FrameRecord(job: opening, frame: 1, state: .done, files: ["0001.png"], attempts: 1, at: Date()))
        await #expect(throws: Problem.self) { try await client.ask(RemoveAsk(job: opening, sender: person)) }
        for job in [opening, title] {
            _ = try await client.ask(ControlAsk(job: job, action: .cancel, sender: person))
        }
        // Also its own jobs, or the owner might never hear how they ended.
        for ask in [RemoveAsk(job: title, sender: codex), RemoveAsk(before: Date(), sender: codex)] {
            let problem = await #expect(throws: Problem.self) { try await client.ask(ask) }
            #expect(problem?.code == .needsApproval)
        }
        for ask in [RemoveAsk(sender: person), RemoveAsk(job: title, before: Date(), sender: person)] {
            await #expect(throws: Problem.self) { try await client.ask(ask) }
        }
        let later = Date().addingTimeInterval(60)
        #expect(try await client.ask(RemoveAsk(before: later, onlyCounts: true, sender: person)).jobs == 2)
        #expect(try await client.ask(HistoryAsk()).count == 2, "counting changes nothing")
        #expect(try await client.ask(RemoveAsk(job: title, sender: person)).jobs == 1)
        #expect(try await client.ask(RemoveAsk(job: title, sender: person)).jobs == 0, "it is gone already")
        #expect(try await client.ask(RemoveAsk(before: later, sender: person)).jobs == 1)
        let status = try await client.ask(StatusAsk())
        let found = try await client.ask(FindAsk(text: "opening 1"))
        #expect(status.ended.isEmpty && found.jobs.isEmpty && found.frames.isEmpty)
        let empty = try await client.ask(HistoryAsk())
        #expect(empty.jobs == [] && empty.count == 0 && empty.submitters.isEmpty)
        // Whoever knows its number still gets everything about it.
        #expect(try await client.ask(ShowAsk(job: opening)).framesDone == 1)
        _ = try await client.ask(ControlAsk(job: opening, action: .resume, sender: person))
        _ = try await client.ask(ControlAsk(job: opening, action: .cancel, sender: person))
        #expect(try await client.ask(HistoryAsk()).jobs?.map(\.job) == [opening])
        // The same with chosen frames.
        #expect(try await client.ask(RemoveAsk(job: opening, sender: person)).jobs == 1)
        _ = try await client.ask(RerenderAsk(job: opening, frames: FrameSet([1]), sender: person))
        #expect(try store.job(opening)?.findings.isRemoved == nil)
        try await close()
    }

    @Test(
        "Approving test frames means the scene that they show, unless somebody says that the new one is fine")
    func approveWhatWasSeen() async throws {
        let client = try client()
        let scene = URL(filePath: home.path).appending(path: "shot.blend")
        try Data("evening".utf8).write(to: scene)
        mac.state.withLock { $0.hold = .queuePaused }
        let job = try await client.ask(
            add("shot", from: person) {
                ($0.frames, $0.testFrames) = (FrameSet(1...240), FrameSet([1, 120]))
            }
        ).job
        let seen = SceneVersion.of(files: [scene]).id
        var facts = SceneFacts(files: [scene.path])
        facts.frames = FrameSet(1...240)
        try store.change(job) {
            ($0.state, $0.findings.scene, $0.findings.version) = (.needsApproval, facts, seen)
        }
        for frame in [1, 120] {
            try store.record(
                FrameRecord(
                    job: job, frame: frame, state: .done, files: ["\(frame).png"], attempts: 1, scene: seen,
                    at: Date()))
        }
        func approve(evenIfChanged: Bool? = nil) async throws -> JobReport {
            try await client.ask(
                ControlAsk(job: job, action: .approve, sender: person, evenIfChanged: evenIfChanged))
        }
        try Data("morning".utf8).write(to: scene)
        let refusal = await #expect(throws: Problem.self) { try await approve() }
        #expect(refusal?.code == .sceneChanged)
        #expect(
            refusal?.message.contains("bullpen rerender \(job) 1,120. ") == true, "\(refusal?.message ?? "")")
        #expect(try store.job(job)?.isApproved == false && store.job(job)?.state == .needsApproval)
        // Saved again with the same content is the same scene.
        try Data("evening".utf8).write(to: scene)
        #expect(try await approve().state != .needsApproval)
        try store.change(job) { ($0.state, $0.isApproved) = (.needsApproval, false) }
        try Data("morning".utf8).write(to: scene)
        #expect(try await approve(evenIfChanged: true).state != .needsApproval)
        #expect(try store.job(job)?.isApproved == true)
        // Without the scene, going on anyway is no way out.
        try store.change(job) { ($0.state, $0.isApproved) = (.needsApproval, false) }
        try FileManager.default.removeItem(at: scene)
        let missing = await #expect(throws: Problem.self) { try await approve(evenIfChanged: true) }
        #expect(
            missing?.code == .notPossibleNow
                && missing?.message.contains("is missing or can't be read") == true)
        // An image that a script puts into its scene isn't the scene, and may never have been there.
        try store.change(job) {
            $0.findings.scene?.files = ["/nowhere/wood.<UDIM>.png"]
            $0.findings.version = SceneVersion.of(files: [URL(filePath: "/nowhere/wood.<UDIM>.png")]).id
        }
        #expect(await engine.scene(sinceTestsOf: job) == .changed)
        #expect(try await approve(evenIfChanged: true).state != .needsApproval)
        // A cache that takes longer to read than anybody waits. Its date says enough.
        try Data("evening".utf8).write(to: scene)
        let cache = URL(filePath: home.path).appending(path: "smoke.vdb")
        try Data().write(to: cache)
        let isRead = DispatchSemaphore(value: 0)
        try store.change(job) {
            $0.findings.scene?.files = [scene.path, cache.path, "/nowhere/wood.<UDIM>.png"]
            $0.findings.uncheckedFiles = ["/nowhere/wood.<UDIM>.png"]
            // Long ago, and new test frames can be from today.
            $0.startedAt = Date(timeIntervalSinceNow: -86400)
        }
        for (rendered, now) in [(-3600.0, Engine.SceneNow.changed), (3600, .same)] {
            for frame in [1, 120] {
                try store.record(
                    FrameRecord(
                        job: job, frame: frame, state: .done, files: ["\(frame).png"], attempts: 1,
                        scene: seen,
                        at: Date(timeIntervalSinceNow: rendered)))
            }
            let found = await engine.scene(sinceTestsOf: job, patience: .milliseconds(100)) { _ in
                isRead.wait()
                return ""
            }
            isRead.signal()
            #expect(found == now)
        }
        try await close()
    }

    @Test("Whoever adds a job hears about frames that are in its folder already")
    func framesThere() async throws {
        let client = try client()
        let folder = URL(filePath: home.path).appending(path: "frames")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["shot_0005.png", "shot_0006.png", "shot_0900.png", "notes.txt"] {
            try Data().write(to: folder.appending(path: name))
        }
        func ask(_ change: (inout AddAsk) -> Void = { _ in }) -> AddAsk {
            add("shot", from: person) {
                ($0.frames, $0.folder) = (FrameSet(1...240), folder.path)
                change(&$0)
            }
        }
        let words =
            "The output folder already has 2 files with frame numbers from this job, such as shot_0005.png. Bullpen will ask you before replacing any of them"
        #expect(try await client.ask(PreviewAsk(job: ask())).framesThere == words)
        let job = try await client.ask(ask())
        #expect(job.details?.warnings == [words])
        try store.change(job.job) { $0.findings.inTheWay = FrameSet([5]) }
        #expect(try await client.ask(ShowAsk(job: job.job)).framesInTheWay == FrameSet([5]))
        let now = try await client.ask(ShowAsk(job: job.job)).details?.warnings
        #expect(now?.count == 1 && now?[0].hasPrefix("Frame 5 is rendered but waits") == true, "\(now ?? [])")
        // What the scene itself gives reason to say, until the job is over.
        var facts = SceneFacts()
        facts.unbaked = ["Cape"]
        try store.change(job.job) { $0.findings.scene = facts }
        #expect(
            try await client.ask(ShowAsk(job: job.job)).details?.warnings?.last?.contains("isn't baked: Cape")
                == true)
        // Somebody who wants to replace them knows that they are there.
        #expect(try await client.ask(PreviewAsk(job: ask { $0.replaces = true })).framesThere == nil)
        #expect(
            try await client.ask(PreviewAsk(job: ask { $0.frames = FrameSet(300...400) })).framesThere == nil)
        try await close()
    }

    @Test(
        "Whoever adds a job hears that another one saves the same frames into its folder, however it was added"
    )
    func sharedFolder() async throws {
        let client = try client()
        let root = URL(filePath: home.path).path(percentEncoded: false)
        func ask(_ frames: String, to folder: String, copies: String? = nil) throws -> AddAsk {
            let frames = try FrameSet(parsing: frames)
            return add("shot", from: person) {
                ($0.frames, $0.folder, $0.copyTo) = (frames, root + folder, copies.map { root + $0 })
            }
        }
        let first = try await client.ask(ask("1-10", to: "/a", copies: "/copies"))
        #expect(first.details?.warnings == nil, "it is alone")
        let words = "shot, job \(first.job), hasn't ended and uses the same folder"
        for (frames, folder, copies, warning) in [
            (
                "5-20", "/a", nil,
                "\(words). If their frames have the same names, one of the two has to wait for your answer"
            ),
            (
                "1-10", "/./a/", nil,
                "\(words). If their frames have the same names, one of the two has to wait for your answer"
            ),
            (
                "1-10", "/b", "/copies",
                "\(words) for copies. If their frames have the same names, some copies can't be made"
            ),
            ("11-20", "/a", nil, nil), ("1-10", "/b", nil, nil),
        ] as [(String, String, String?, String?)] {
            let job = try ask(frames, to: folder, copies: copies)
            #expect(
                try await client.ask(PreviewAsk(job: job)).folderProblem == warning, "\(frames) \(folder)")
            let added = try await client.ask(job)
            #expect(added.details?.warnings == warning.map { [$0] }, "\(frames) \(folder)")
            _ = try await client.ask(ControlAsk(job: added.job, action: .cancel, sender: person))
        }
        _ = try await client.ask(ControlAsk(job: first.job, action: .cancel, sender: person))
        #expect(try await client.ask(PreviewAsk(job: try ask("1-10", to: "/a"))).folderProblem == nil)
        try await close()
    }

    @Test("The report of a job with one frame says which version of its file is meant")
    func whichFile() async throws {
        let client = try client()
        let folder = URL(filePath: home.path).appending(path: "one")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("frame".utf8).write(to: folder.appending(path: "b.png"))
        try Data("a pass".utf8).write(to: folder.appending(path: "c.png"))
        mac.state.withLock { $0.hold = .queuePaused }
        for frames in [1, 2] {
            let job = try await client.ask(
                add("still") { ($0.frames, $0.folder) = (FrameSet(1...frames), folder.path) }
            ).job
            let files = ["c.png", "b.png"]
            try store.record(
                FrameRecord(
                    job: job, frame: 1, state: .done, files: files, attempts: 1,
                    stamp: FrameStamp.of(files, in: folder), at: Date()))
            let latest = try #require(try await client.ask(ShowAsk(job: job)).latestFrame)
            #expect(latest.file?.hasSuffix("/b.png") == true && latest.bytes == (frames == 1 ? 5 : nil))
            #expect((latest.savedAt.map { abs($0.timeIntervalSinceNow) < 60 } ?? false) == (frames == 1))
        }
        try await close()
    }

    @Test("A job says that it renders frames before anybody knows how many")
    func awaitsScene() async throws {
        let client = try client()
        let scene = try await client.ask(add("opening") { $0.frames = nil })
        #expect(scene.framesTotal == nil && scene.awaitsScene == true)
        let whole = try await client.ask(add("note") { ($0.command, $0.frames) = (["/bin/echo", "a"], nil) })
        #expect(whole.framesTotal == nil && whole.awaitsScene == nil)
        let known = try await client.ask(add("closing") { $0.frames = FrameSet(1...9) })
        #expect(known.framesTotal == 9 && known.awaitsScene == nil)
        try await close()
    }

    @Test("Somebody with the same name in another project hears whose job it is, and where that one works")
    func sameNameElsewhere() async throws {
        let client = try client()
        let job = try await client.ask(add("opening")).job
        for (sender, words) in [
            (
                Sender(name: "Claude Code", project: "/projects/two"),
                "belongs to Claude Code in /projects/one. Only"
            ),
            (codex, "belongs to Claude Code. Only"),
        ] {
            let problem = await #expect(throws: Problem.self) {
                try await client.ask(NoteAsk(job: job, note: "Warmer", sender: sender))
            }
            #expect(problem?.code == .needsApproval && problem?.message.contains(words) == true)
        }
        try await close()
    }

    @Test("Whoever adds a job hears that the program for its end can't run yet, and it is added all the same")
    func programForTheEnd() async throws {
        let client = try client()
        let work = URL(filePath: home.path).appending(path: "work").path(percentEncoded: false)
        let tools = work + "/tools"
        try FileManager.default.createDirectory(atPath: tools, withIntermediateDirectories: true)
        for (file, mode) in [
            ("here.sh", 0o755), ("plain.sh", 0o644), ("tools/listed", 0o755), ("tools/plain", 0o644),
        ] {
            #expect(FileManager.default.createFile(atPath: "\(work)/\(file)", contents: Data()))
            chmod("\(work)/\(file)", mode_t(mode))
        }
        func ask(_ program: String) -> AddAsk {
            add("shot", from: person) {
                ($0.directory, $0.environment, $0.afterwards) = (work, ["PATH": tools], [program, "{state}"])
            }
        }
        let places = "neither in the working folder \(work) nor in PATH (\(tools))"
        for (program, what) in [
            ("./here.sh", nil), ("here.sh", nil), ("\(work)/here.sh", nil), ("listed", nil),
            ("./{name}.sh", nil), ("{folder}/done.sh", nil), ("/bin/echo", nil),
            ("./none.sh", "\(work)/none.sh, which doesn't exist"), ("none", "none, which is \(places)"),
            ("echo", "echo, which is \(places)"), ("plain", "plain, which is \(places)"),
            ("~/none.sh", "\(work)/~/none.sh, which doesn't exist"),
            ("./plain.sh", "\(work)/plain.sh, which isn't executable"),
            ("plain.sh", "\(work)/plain.sh, which isn't executable"),
            ("../work/tools", "\(tools), which is a folder"),
        ] as [(String, String?)] {
            let warning = what.map {
                "The command for the end of the job needs \($0). It won't run unless that changes before the job ends"
            }
            #expect(try await client.ask(PreviewAsk(job: ask(program))).afterwardsProblem == warning)
            #expect(
                try await client.ask(ask(program)).details?.warnings == warning.map { [$0] }, "\(program)")
        }
        try await close()
    }

    @Test("An earlier job says what it was added with, and one like it gets its variables from the service")
    func again() async throws {
        let client = try client()
        let work = URL(filePath: home.path).appending(path: "work").path(percentEncoded: false)
        for name in ["Tests_v012", "tests_v20300115"] {
            try FileManager.default.createDirectory(
                atPath: "\(work)/\(name)", withIntermediateDirectories: true)
        }
        func again(_ job: JobID) async throws -> JobReport.Again {
            try #require(try await client.ask(ShowAsk(job: job, again: true)).again)
        }
        let waiting = try await client.ask(add("other")).job
        let ended = try await client.ask(add("gone")).job
        _ = try await client.ask(ControlAsk(job: ended, action: .cancel, sender: me))
        let job = try await client.ask(
            add("opening") {
                $0.environment = ["PATH": "/tools", "TOKEN": "don't tell"]
                ($0.directory, $0.folder, $0.copyTo) = (work, work + "/tests_v007", work + "/copies")
                ($0.frames, $0.testFrames, $0.firstFrames) = (
                    FrameSet(1...9), FrameSet([5]), FrameSet([1, 9])
                )
                ($0.everyNth, $0.restInBackground, $0.allowPauses) = (3, true, false)
                ($0.afterwards, $0.workload, $0.note) = (["./done.sh", "{state}"], .cpu, "Too dark")
                ($0.placement, $0.replaces, $0.waitsFor) = (.byHand(.hold), true, [waiting, ended])
                $0.inputs = ["/projects/one/opening.blend", "/projects/one/sky.exr"].map {
                    InputFile(file: $0, bytes: 1, modifiedAt: Date(), inode: 1)
                }
            }
        ).job
        let earlier = try await again(job)
        #expect(earlier.inputs == ["/projects/one/sky.exr"], "its command names the scene already")
        let expected = [
            "--frames 1-9 --test-frames 5 --first-frames 1,9 --every 3 --rest-in-background",
            "--to \(work)/tests_v007 --copy-to \(work)/copies --then '\(work)/done.sh {state}'",
            "--priority hold --estimate 2h --memory 1GB --cpu --no-pauses",
        ]
        #expect(
            CommandLineText.quoted(earlier.options.typed) == expected.joined(separator: " "),
            "the note and the leave to replace frames aren't for the next job")
        #expect(earlier.command == ["blender", "-b", "/projects/one/opening.blend", "-a"])
        #expect(earlier.directory == work && earlier.options.name == nil && earlier.waitsFor == [waiting])
        #expect(earlier.nextFolder == work + "/tests_v013" && earlier.nextCopies == work + "/copies_v001")
        #expect(earlier.isSavingFrames == true && earlier.otherFolder == nil)
        #expect(earlier.variables == ["TOKEN"])
        let words = String(decoding: try Wire.encode(earlier), as: UTF8.self)
        #expect(!words.contains("don't tell") && !words.contains("/tools"))

        let next = try await client.ask(earlier.ask(like: job, path: "/mine", sender: me))
        #expect(try store.job(next.job)?.request.environment == ["PATH": "/tools", "TOKEN": "don't tell"])
        var other = earlier.ask(like: job, ["/bin/echo"], path: "/mine", sender: me)
        other.environment["TOKEN"] = "new"
        let changed = try await client.ask(other).job
        #expect(try store.job(changed)?.request.environment == ["PATH": "/mine", "TOKEN": "new"])
        // A command of somebody else could print them.
        let foreign = earlier.ask(like: job, ["/usr/bin/env"], path: "", sender: codex)
        for isPreview in [true, false] {
            let refusal = await #expect(throws: Problem.self) {
                if isPreview {
                    _ = try await client.ask(PreviewAsk(job: foreign))
                } else {
                    _ = try await client.ask(foreign)
                }
            }
            #expect(refusal?.code == .needsApproval && refusal?.message.contains("submit it again") == true)
        }
        // It never rendered anything, so its folder is free.
        _ = try await client.ask(ControlAsk(job: job, action: .cancel, sender: me))
        let free = try await again(job)
        #expect(free.nextFolder == nil && free.isSavingFrames == nil)
        #expect(try await client.ask(ShowAsk(job: job)).again == nil)

        let turn = try await client.ask(TurnAsk(command: ["./all.sh"], directory: work, sender: me)).job
        let refusal = await #expect(throws: Problem.self) { try await again(turn) }
        #expect(refusal?.message.contains("only that terminal can start it again") == true)
        try await close()
    }

    @Test("A job whose rest went to the background comes back with its early frames where they were")
    func againWithRest() async throws {
        let client = try client()
        func again(_ name: String, at placement: Placement, then later: Placement? = nil) async throws
            -> String
        {
            let job = try await client.ask(
                add(name) {
                    ($0.frames, $0.firstFrames, $0.restInBackground) = (FrameSet(1...20), FrameSet([1]), true)
                    $0.placement = placement
                }
            ).job
            if later != nil {
                _ = try await client.ask(PriorityAsk(job: job, placement: .byHand(.hold), sender: me))
            }
            try store.record(
                FrameRecord(job: job, frame: 1, state: .done, files: [], seconds: 5, attempts: 1, at: Date()))
            await engine.decide()
            if let later { _ = try await client.ask(PriorityAsk(job: job, placement: later, sender: me)) }
            #expect(try store.job(job)?.placement == later ?? .background)
            #expect(try store.job(job)?.request.restInBackground == nil)
            let options = try #require(try await client.ask(ShowAsk(job: job, again: true)).again).options
            return CommandLineText.quoted(options.typed)
        }
        let early = "--frames 1-20 --first-frames 1 --rest-in-background"
        #expect(try await again("one", at: .automatic) == early + " --estimate 2h --memory 1GB")
        #expect(
            try await again("two", at: .background)
                == early + " --priority background --estimate 2h --memory 1GB")
        // The place that somebody chose later was only for the rest.
        #expect(
            try await again("three", at: .automatic, then: .byHand(.next))
                == early + " --estimate 2h --memory 1GB")
        try await close()
    }

    @Test("The folders for another job like one that hasn't ended are free, and never the same")
    func foldersForAgain() async throws {
        let client = try client()
        let work = URL(filePath: home.path).appending(path: "work").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: work + "/up_v001", withIntermediateDirectories: true)
        func again(_ name: String, _ change: (inout AddAsk) -> Void) async throws -> JobReport.Again {
            let job = try await client.ask(add(name, change)).job
            return try #require(try await client.ask(ShowAsk(job: job, again: true)).again)
        }
        let both = try await again("both") { ($0.folder, $0.copyTo) = (work + "/c_v001", work + "/c_v002") }
        #expect(both.nextFolder == work + "/c_v003" && both.nextCopies == work + "/c_v004")
        // Only the scene knows its folder, and nobody has opened that yet.
        let scene = try await again("scene") {
            ($0.command[2], $0.name, $0.copyTo) = (work + "/shot.blend", "../up", work + "/d")
        }
        #expect(scene.nextFolder == nil && scene.isSavingFrames == true)
        #expect(scene.otherFolder == work + "/-up_v001" && scene.nextCopies == work + "/d_v001")
        let whole = try await again("whole") { $0.command = ["./all.sh"] }
        #expect(whole.isSavingFrames == nil && whole.otherFolder == nil)
        try await close()
    }

    @Test("A drive that doesn't answer holds up neither the other questions nor for long the one about it")
    func againOnSlowDrive() async throws {
        let workshop = try Workshop(home: home, store: store, environment: [:])
        let (isOver, hasBegun) = (DispatchSemaphore(value: 0), Shared(false))
        defer { isOver.signal() }
        let desk = Desk(
            engine: engine, store: store, workshop: workshop, station: MacStation(macmon: nil), caller: nil,
            isWritable: { _ in
                hasBegun.withLock { $0 = true }
                _ = isOver.wait(timeout: .now() + 20)
                return true
            })
        let job = try await client().ask(add("opening") { $0.folder = home.path + "/frames_v001" }).job
        func ask<A: Ask>(_ ask: A) async throws -> A.Answer {
            try Wire.answer(to: A.self, from: await desk.answer(try Wire.line(asking: ask, id: 1)))
        }
        let began = ContinuousClock.now
        async let again = ask(ShowAsk(job: job, again: true)).again
        try await waitUntil("it looks at the drive") { hasBegun.withLock { $0 } }
        _ = try await ask(ShowAsk(job: job))
        #expect(ContinuousClock.now - began < .seconds(2.5))
        let answer = try #require(try await again)
        #expect(answer.nextFolder == nil && answer.isSavingFrames == true)
        #expect(ContinuousClock.now - began < .seconds(10))
        try await close()
    }

    @Test("A preview says where a job would stand, refuses what adding would, and saves nothing")
    func preview() async throws {
        let client = try client()
        let opening = try await client.ask(add("opening") { $0.frames = FrameSet(1...240) }).job
        _ = try await running("opening")
        let closing = try await client.ask(add("closing")).job
        func preview(_ change: (inout AddAsk) -> Void = { _ in }) async throws -> PreviewAsk.Answer {
            try await client.ask(PreviewAsk(job: add("title", from: person, change)))
        }
        let usual = try await preview()
        #expect(usual.name == "title" && usual.line == [opening, closing, nil] && usual.pauses == nil)
        #expect(usual.startsNow == false && usual.reason?.isEmpty == false && usual.finish != nil)
        let first = try await preview { $0.placement = .first }
        #expect(first.line == [opening, nil, closing] && first.pauses == opening)
        #expect(first.finish!.latest < usual.finish!.latest)
        #expect(try await preview { $0.placement = .byHand(.next) }.line == [opening, nil, closing])
        #expect(usual.sizeBytes == nil, "nobody has rendered it yet")
        try store.change(opening) { $0.startedAt = Date() }
        for frame in 1...2 {
            try store.record(
                FrameRecord(
                    job: opening, frame: frame, state: .done, files: ["\(frame).png"], attempts: 1,
                    bytes: Int64(frame) * 20_000_000, at: Date()))
        }
        let details = try #require(try await client.ask(ShowAsk(job: opening)).details)
        #expect(details.bytes == 60_000_000 && details.bytesLeft == 238 * 30_000_000)
        #expect(details.warnings == nil)
        try store.change(opening) { $0.findings.folder = "/films/one" }
        // Room for the frames, and not for what has to stay free beside them.
        mac.state.withLock { $0.freeDisk = 52_000_000_000 }
        let tight = try #require(try await client.ask(ShowAsk(job: opening)).details?.warnings?.first)
        #expect(
            tight.hasPrefix("The frames that are left need about 7.1 GB. Their drive has 52 GB free"),
            "\(tight)")
        // A drive only for copies may fill up to the end.
        try store.change(opening) { $0.request.copyTo = "/Volumes/Second/one" }
        let both = try #require(try await client.ask(ShowAsk(job: opening)).details?.warnings)
        #expect(both.count == 1 && both[0].hasPrefix("The frames"), "\(both)")
        try store.change(opening) { $0.request.copyTo = nil }
        mac.state.withLock { $0.freeDisk = nil }
        let again = try await client.ask(
            PreviewAsk(job: add("opening", from: person) { $0.frames = FrameSet(1...10) }))
        #expect(again.sizeBytes == 300_000_000 && again.bytesPerFrame == 30_000_000)
        await #expect(throws: Problem.self) {
            _ = try await preview { ($0.folder, $0.copyTo) = ("/films/one", "/films/one") }
        }
        let small = try await preview { ($0.workload, $0.memoryBytes) = (.cpu, 1 << 20) }
        #expect(small.startsNow == true && small.reason == nil)
        await #expect(throws: Problem(.noSuchJob, "There is no job 99")) {
            _ = try await preview { $0.waitsFor = [JobID(99)] }
        }
        await #expect(throws: Problem(.noSuchJob, "There is no job 99")) {
            _ = try await preview { $0.placement = .byHand(.after(JobID(99))) }
        }
        // An agent's job waits in its usual place until the owner allows another one.
        #expect(
            try await client.ask(PreviewAsk(job: add("title", from: codex) { $0.placement = .first })).line
                == [opening, closing, nil])
        #expect(try store.everyJob().map(\.id) == [opening, closing])
        // It is what happens when the job is added.
        let added = try await client.ask(add("title", from: person)).job
        #expect(try await client.ask(StatusAsk()).line.map(\.job) == [closing, added])
        try await close()
    }

    @Test("A render that has room beside it isn't said to pause")
    func effectBeside() async throws {
        let client = try client()
        _ = try await client.ask(add("opening") { $0.frames = FrameSet(1...240) })
        _ = try await running("opening")
        let small = try await client.ask(
            add("small", from: codex) { ($0.workload, $0.memoryBytes) = (.cpu, 1 << 20) }
        ).job
        await #expect(throws: Problem.self) {
            try await client.ask(PriorityAsk(job: small, placement: .first, sender: codex))
        }
        let request = try #require(try await client.ask(RequestsAsk()).open.first)
        #expect(request.effect != nil && request.effect?.pauses == nil)
        try await close()
    }

    @Test("An agent doesn't get ahead of others through a job of its own that leaves the line")
    func sideDoor() async throws {
        let client = try client()
        _ = try await client.ask(add("rendering"))
        let mine = try await client.ask(add("mine")).job
        let own = try await client.ask(add("own", from: codex)).job
        let behind = try await client.ask(add("behind", from: codex) { $0.placement = .byHand(.after(own)) })
            .job
        let waiting = try await client.ask(
            add("placed by me", from: person) { $0.placement = .byHand(.after(mine)) }
        ).job
        func line() async throws -> [JobID] { try await client.ask(StatusAsk()).line.map(\.job) }
        #expect(try await line() == [mine, waiting, own, behind])
        _ = try await client.ask(ControlAsk(job: own, action: .cancel, sender: codex))
        #expect(try await line() == [mine, waiting, behind])
        #expect(try store.job(behind)?.placement == .automatic)
        // What the owner decides stays.
        _ = try await client.ask(
            PriorityAsk(job: behind, placement: .byHand(.after(JobID(1))), sender: person))
        #expect(try await line() == [behind, mine, waiting])
        try await close()
    }

    @Test(
        "A job behind another one waits for it, also while that one is paused, and doesn't pass others when it moves"
    )
    func behindOneThatMoves() async throws {
        let client = try client()
        _ = try await client.ask(add("rendering"))
        let held = try await client.ask(add("held", from: codex) { $0.placement = .byHand(.hold) }).job
        let mine = try await client.ask(add("mine")).job
        let behind = try await client.ask(add("behind", from: codex) { $0.placement = .byHand(.after(held)) })
            .job
        await engine.decide()
        #expect(
            try store.job(behind)?.placement == .byHand(.after(held)),
            "it never starts before the one in front")
        // It goes back to where its age puts it, and that is ahead of mine. The one behind it is younger.
        _ = try await client.ask(ControlAsk(job: held, action: .resume, sender: codex))
        await engine.decide()
        #expect(try await client.ask(StatusAsk()).line.map(\.job) == [held, mine, behind])

        let front = try await client.ask(add("front", from: codex)).job
        let last = try await client.ask(add("last", from: codex) { $0.placement = .byHand(.after(front)) })
            .job
        _ = try await client.ask(ControlAsk(job: front, action: .pause, sender: codex))
        await engine.decide()
        #expect(try store.job(last)?.placement == .byHand(.after(front)))
        // The owner's choice counts, however late it came.
        let next = try await client.ask(add("next", from: person) { $0.placement = .byHand(.next) }).job
        _ = try await client.ask(ControlAsk(job: front, action: .cancel, sender: codex))
        #expect(try await client.ask(StatusAsk()).line.first?.job == next)
        #expect(try store.job(last)?.placement == .automatic)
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
        #expect(await problem(add("a") { $0.folder = "frames" })?.contains("absolute folder paths") == true)
        #expect(await problem(add("a") { $0.command = ["blender", "a.blend", "-f"] }) == "-f needs a value")
        #expect(
            await problem(
                add("a") {
                    $0.command = ["./export.sh"]
                    $0.frames = FrameSet([1])
                })?.contains("To use a frame range, also give the command for a single frame") == true)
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
        let names = try await client.ask(SettingsAsk()).settings.map(\.name)
        #expect(names == Settings.keys.map(\.name).filter { $0 != "battery" }, "this Mac has no battery")
        mac.state.withLock { $0.power = .init(isOnBattery: false, percent: 90) }
        await engine.decide()
        #expect(try await client.ask(SettingsAsk()).settings.count == Settings.keys.count)
        _ = try await client.ask(add("opening"))
        _ = try await client.ask(add("closing"))
        #expect(jobs.withLock { $0["closing"] } == nil)
        func gpuJobs(_ value: String, by sender: Sender? = nil) async throws -> [SettingsAsk.Setting] {
            try await client.ask(SettingsAsk(name: "gpu-jobs", value: value, sender: sender)).settings
        }
        // It can cost the renders of everybody else.
        let refused = await #expect(throws: Problem.self) { try await gpuJobs("2", by: codex) }
        #expect(refused?.code == .needsApproval)
        let spaced = await #expect(throws: Problem.self) { try await gpuJobs(" 2", by: codex) }
        #expect(spaced?.code == .needsApproval, "a space around it changes nothing")
        let answer = try await gpuJobs("2", by: person)
        #expect(
            answer == [.init(name: "gpu-jobs", title: "GPU jobs at once", value: "2", text: "2", most: "2")])
        _ = try await running("closing")
        for value in ["3", "none"] {
            await #expect(throws: Problem(.badRequest, "gpu-jobs takes 1 or 2")) {
                try await gpuJobs(value, by: person)
            }
        }
        #expect(try Settings(from: store).limits.graphicsJobs == 2)
        #expect(try await gpuJobs("1", by: codex).first?.value == "1", "less is never a risk")
        try await close()
    }

    @Test("Two settings changed at the same moment are both changed")
    func settingsAtOnce() async throws {
        let (one, two) = (try client(), try client())
        for round in 1...50 {
            async let first = one.ask(SettingsAsk(name: "retries", value: "\(round % 20)"))
            async let second = two.ask(SettingsAsk(name: "battery", value: "\(round)%"))
            _ = try await (first, second)
            let now = await engine.settings
            #expect(now.retries == round % 20 && now.battery == round)
            #expect(try Settings(from: store) == now)
        }
        try await close()
    }

    @Test("What a job carries has a limit, so that everybody can still read the queue")
    func limits() async throws {
        let client = try client()
        let long = String(repeating: "x", count: 10_001)
        await #expect(throws: Problem.self) { try await client.ask(add("a") { $0.note = long }) }
        await #expect(throws: Problem.self) { try await client.ask(add("a") { $0.name = long }) }
        await #expect(throws: Problem.self) {
            try await client.ask(add("a") { $0.command = Array(repeating: long, count: 11) })
        }
        for seconds in [Double.greatestFiniteMagnitude, -1, 0] {
            await #expect(throws: Problem.self) {
                try await client.ask(add("a") { $0.expectedSeconds = seconds })
            }
        }
        await #expect(throws: Problem.self) { try await client.ask(add("a") { $0.memoryBytes = -1 }) }
        let words =
            ["blender", "-b", "a.blend", "-a"]
            + Array(repeating: String(repeating: "y", count: 900), count: 20)
        let job = try await client.ask(
            add("a") {
                $0.command = words
                $0.note = String(long.dropLast())
            }
        ).job
        await #expect(throws: Problem.self) {
            try await client.ask(NoteAsk(job: job, note: long, sender: me))
        }
        let listed = try #require(try await client.ask(StatusAsk()).rendering.first)
        #expect(listed.command.last == "…" && listed.note?.count == 200)
        let shown = try await client.ask(ShowAsk(job: job))
        #expect(shown.command == words && shown.note?.count == 10_000)
        try await close()
    }

    @Test("A client that floods the service or never reads slows down only itself")
    func badClients() async throws {
        func raw() throws -> Int32 {
            let file = socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(SocketAddress(home.socket)?.use { connect(file, $0, $1) } == 0)
            return file
        }
        let good = try client()
        let job = try await good.ask(add("opening")).job
        for number in 0..<400 {
            store.note(.frame, "\(number) " + String(repeating: "x", count: 900), for: job, at: Date())
        }
        func twentyAnswers() async throws -> Duration {
            let began = ContinuousClock.now
            for _ in 0..<20 { _ = try await good.ask(StatusAsk()) }
            return ContinuousClock.now - began
        }
        let calm = try await twentyAnswers()
        var files: [Int32] = []
        defer { for file in files { Darwin.close(file) } }
        for _ in 0..<6 {
            let file = try raw()
            files.append(file)
            _ = fcntl(file, F_SETFL, O_NONBLOCK)
            // Asks for a lot, and never reads any of it.
            let line = try Wire.line(asking: LogAsk(job: job), id: 1) + Data("\n".utf8)
            for _ in 0..<300 { _ = line.withUnsafeBytes { write(file, $0.baseAddress, $0.count) } }
        }
        try await settle()
        // How long that takes depends on the Mac and on what else it is doing, so it is compared with a calm moment.
        #expect(try await twentyAnswers() < calm * 5 + .seconds(1))
        try await close()
    }

    @Test("A question that is too long gets an answer that says so")
    func tooLong() async throws {
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(SocketAddress(home.socket)?.use { connect(file, $0, $1) } == 0)
        let connection = Connection(file)
        Task { try? await connection.send(Data(repeating: 65, count: Wire.longestLine + 10)) }
        var lines = connection.lines.makeAsyncIterator()
        let answer = try #require(try await lines.next())
        #expect(String(decoding: answer, as: UTF8.self).contains("The message is too long"))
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
        #expect(report.programs == nil && report.history == nil, "nobody asked for them")
        let more = try await client.ask(MacAsk(programs: true, history: true))
        #expect(more.programs?.isEmpty == false && more.history == [])
        try await close()
    }

    @Test("A job says how long its frames took, and where the newest one is")
    func frameNumbers() async throws {
        let client = try client()
        let ask = add("opening") {
            ($0.folder, $0.frames, $0.placement) = ("/out/opening", FrameSet(1...300), .byHand(.hold))
        }
        let job = try await client.ask(ask).job
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // The last frame of the job isn't the one that finished last.
        for (place, frame) in (Array(2...250) + [1]).enumerated() {
            var record = FrameRecord(
                job: job, frame: frame, state: .done, files: ["depth/0\(frame).exr", "z\(frame).png"],
                seconds: frame == 7 ? 100 : 10, attempts: frame == 7 ? 2 : 1,
                at: start.addingTimeInterval(Double(place)))
            if frame == 9 { (record.state, record.files) = (.failed, []) }
            try store.record(record)
        }
        let report = try await client.ask(ShowAsk(job: job))
        #expect(report.latestFrame?.frame == 1 && report.latestFrame?.file == "/out/opening/z1.png")
        #expect(report.details?.frameTimes?.count == 200)
        let timing = try #require(report.details?.timing)
        #expect(timing.slowest == .init(frame: 7, seconds: 100) && timing.fastest.seconds == 10)
        #expect(timing.recentSeconds == 10 && abs(timing.averageSeconds - (2480 + 100) / 249) < 1e-9)
        #expect(report.secondsPerFrame == timing.averageSeconds)
        #expect(
            report.details?.framesRerendered == FrameSet([7]) && report.details?.framesFailed == FrameSet([9])
        )
        // Frame 100 finished at the 98th second, 10 seconds after it began.
        try store.record(gpuReset: start.addingTimeInterval(97.5))
        try store.change(job) {
            $0.findings.scene = SceneFacts()
            $0.findings.version = "new"
        }
        var late = FrameRecord(
            job: job, frame: 260, state: .done, files: ["z260.xyz"], seconds: 10, attempts: 1, scene: "old",
            isChecked: false, at: start.addingTimeInterval(1000))
        try store.record(late)
        late.frame = 261
        late.scene = "new"
        try store.record(late)
        let more = try #require(try await client.ask(ShowAsk(job: job)).details)
        #expect(more.framesDuringReset == FrameSet(100...109))
        #expect(more.framesUnchecked == FrameSet([260, 261]) && more.scene?.olderFrames == FrameSet([260]))
        try store.forget([260, 261], of: job)
        #expect(try await client.ask(ShowAsk(job: job)).latestFrame?.frame == 1)
        #expect(try await client.ask(ShowAsk(job: job, everyFrame: true)).details?.frameTimes?.count == 249)
        #expect(try await client.ask(StatusAsk()).line.first?.workload == .gpu)
        try await close()
    }

    @Test("Issues of the last week are listed once, newest first, with the job they hit")
    func issues() async throws {
        let client = try client()
        #expect(try await client.ask(IssuesAsk()).issues.isEmpty)
        let job = try await client.ask(add("opening") { $0.placement = .byHand(.hold) }).job
        let now = Date()
        func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }
        store.note(.failed, "Too long ago", for: job, at: ago(200))
        store.note(.retry, "Blender crashed. Retry 1 of 3", for: job, at: ago(5))
        store.note(.frame, "Frame 4 finished", for: job, at: ago(4))
        store.note(.gpuReset, "The GPU was reset", for: job, at: ago(2))
        try store.record(gpuReset: ago(2).addingTimeInterval(-3))
        try store.record(gpuReset: ago(1))
        let found = try await client.ask(IssuesAsk())
        #expect(found.days == 7)
        #expect(found.issues.map(\.kind) == ["gpu_reset", "gpu_reset", "retry"])
        #expect(found.issues.map(\.name) == [nil, "opening", "opening"])
        // However many jobs a hot night hits, a crash stays in the list.
        for minute in 0..<120 { store.note(.hot, "Hot", for: job, at: ago(Double(minute) / 60)) }
        #expect(try await client.ask(IssuesAsk()).issues.contains { $0.kind == "retry" })
        try await close()
    }

    // MARK: Turns

    private func turn(_ name: String) -> TurnAsk {
        var ask = TurnAsk(command: ["./\(name).sh"], directory: "/", sender: me)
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
        await #expect(throws: Problem.self) { try await client.ask(TurnEndAsk(job: first.job, exitCode: 0)) }
        try await close()
    }

    @Test("A script that needs more memory than this Mac can give is refused, and isn't left waiting")
    func tooBigTurn() async throws {
        var ask = turn("one")
        // The pretend Mac has 128 GB, and 8 of them stay free.
        ask.memoryBytes = 121 << 30
        let words = "Can't start. Needs 121 GB of memory. The current limit is 120 GB"
        let (client, big) = (try client(), ask)
        await #expect(throws: Problem(.notPossibleNow, words)) { try await client.ask(big) }
        #expect(try store.queue().isEmpty)
        ask.memoryBytes = 120 << 30
        _ = try await client.ask(ask)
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

    @Test("Nobody else can end a turn, or take it for their own")
    func foreignTurn() async throws {
        let client = try client()
        let job = try await client.ask(turn("one")).job
        #expect(try await client.ask(TurnWaitAsk(job: job)).mayRun)
        let stranger = try self.client()
        let words = Problem(.notPossibleNow, "The turn of one.sh belongs to another terminal, or is over")
        await #expect(throws: words) { try await stranger.ask(TurnEndAsk(job: job, exitCode: 0)) }
        await #expect(throws: words) { try await stranger.ask(TurnWaitAsk(job: job)) }
        await #expect(throws: words) { try await stranger.ask(TurnStartedAsk(job: job, process: 1)) }
        #expect(try store.job(job)?.state == .rendering)
        try await close()
    }

    @Test("A script that goes on without its terminal keeps its place until it ends")
    func scriptOutlivesTerminal() async throws {
        let script = Process()
        script.executableURL = URL(filePath: "/bin/sleep")
        // Longer than the slowest Mac needs to get to the end of this test.
        script.arguments = ["600"]
        try script.run()
        defer { script.terminate() }
        var client: Client? = try client()
        let job = try #require(try await client?.ask(turn("one"))).job
        #expect(try await client?.ask(TurnWaitAsk(job: job)).mayRun == true)
        _ = try await client?.ask(TurnStartedAsk(job: job, process: script.processIdentifier))
        #expect(try store.job(job)?.findings.program?.pid == script.processIdentifier)
        client = nil
        try await Task.sleep(for: .milliseconds(1500))
        #expect(try store.job(job)?.state == .rendering, "it still uses the Mac")
        script.terminate()
        script.waitUntilExit()
        try await waitUntil("its place is free") { try store.job(job)?.state == .failed }
        try await close()
    }

    @Test("Stopped at a checkpoint, a script is told to end, and keeps its place until it has")
    func stopTurn() async throws {
        let client = try client()
        let job = try await client.ask(turn("one")).job
        #expect(try await client.ask(TurnWaitAsk(job: job)).mayRun)
        let early = await #expect(throws: Problem.self) {
            try await client.ask(ControlAsk(job: job, action: .stopAfterFrame, sender: person))
        }
        #expect(early?.message.contains("hasn't offered a pause") == true, "it might never come to one")
        #expect(try await client.ask(TurnCheckpointAsk(job: job)).mayRun)
        _ = try await client.ask(ControlAsk(job: job, action: .stopAfterFrame, sender: person))
        #expect(try await client.ask(TurnCheckpointAsk(job: job)).mayRun == false)
        #expect(try await client.ask(TurnCancelledAsk(job: job)).mayRun == false)
        #expect(await engine.isBusy, "the script may still be cleaning up")
        _ = try await client.ask(TurnEndAsk(job: job, exitCode: 6))
        try await waitUntil("its place is free") { await !engine.isBusy }
        #expect(try store.job(job)?.state == .cancelled)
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
        // A running script asked before the cancel, and has its answer.
        if isRunning { #expect(try await waiting.value) }
        _ = try await self.client().ask(ControlAsk(job: job, action: .cancel, sender: person))
        #expect(try await listening.value == false)
        #expect(try await waiting.value == isRunning)
        _ = try? await client.ask(TurnEndAsk(job: job, exitCode: 130))
        try await waitUntil("its place is free") { await !engine.isBusy }
        #expect(try store.job(job)?.state == .cancelled)
        try await close()
    }
}

/// These need no service.
@Suite("What a command says about its job")
struct CommandNameTests {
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
