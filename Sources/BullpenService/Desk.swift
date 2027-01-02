import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation

/// Answers one client. Every question goes through here, whether it comes from the app, the command or a script.
public actor Desk {
    private let engine: Engine
    private let store: Store
    private var space: Space { Space(store: store) }
    private let requests: Requests
    private let workshop: Workshop
    private let updates: Updates?
    private let station: MacStation
    private let caller: ProcessIdentity?
    /// Turns that this client holds or waits for. They end with it.
    private var turns: Set<JobID> = []
    /// Scripts of this client that run inside another job.
    private var steps: Set<UUID> = []
    /// The scripts of those turns, once they run.
    private var scripts: [JobID: ProcessIdentity] = [:]
    private var isClosed = false
    private var open = 0
    /// Far more than any client needs at once.
    private static let mostQuestions = 200
    /// Answers that may be on their way at once.
    private var places = 8
    private var queued: [CheckedContinuation<Void, Never>] = []

    /// Whether something can be made in a folder. It can take forever on a drive that doesn't answer.
    private let isWritable: @Sendable (String) -> Bool

    public init(
        engine: Engine, store: Store, workshop: Workshop, station: MacStation, updates: Updates? = nil,
        caller: ProcessIdentity?,
        isWritable: @escaping @Sendable (String) -> Bool = { FileManager.default.isWritableFile(atPath: $0) }
    ) {
        self.isWritable = isWritable
        self.updates = updates
        self.engine = engine
        self.store = store
        requests = Requests(engine: engine, store: store)
        self.workshop = workshop
        self.station = station
        self.caller = caller
    }

    /// Talks to a client until it leaves. Its questions are answered side by side, because some take hours.
    public static func serve(_ connection: Connection, at desk: Desk) async {
        do {
            for try await line in connection.lines {
                guard await desk.begin() else {
                    let problem = Problem(.notPossibleNow, "Too many questions are open at once")
                    // Waits until the client takes it, so a flood slows down only itself.
                    try await connection.send(try Wire.line(refusing: Wire.id(of: line), because: problem))
                    continue
                }
                Task {
                    // An answer is only worked out when the client has taken most of the earlier ones.
                    let takesLong = Self.mayTakeHours(line)
                    if !takesLong { await desk.takePlace() }
                    let answer = await desk.answer(line)
                    // A client that left has no use for it.
                    try? await connection.send(answer)
                    if !takesLong { await desk.leavePlace() }
                    await desk.end()
                }
            }
        } catch {
            let problem = Problem(.badRequest, "The message is too long")
            if error as? Connection.Failure == .lineTooLong,
                let line = try? Wire.line(refusing: nil, because: problem)
            {
                try? await connection.send(line)
            }
        }
        connection.close()
        await desk.close()
    }

    private func begin() -> Bool {
        guard open < Self.mostQuestions else { return false }
        open += 1
        return true
    }
    private func end() { open -= 1 }

    /// Questions that wait for something to happen. They must not hold up the others.
    private static func mayTakeHours(_ line: Data) -> Bool {
        let name = (try? Wire.envelope(of: line))?.ask
        return [TurnWaitAsk.name, TurnInsideAsk.name, TurnCheckpointAsk.name, TurnCancelledAsk.name].contains(
            name)
    }

    /// Waits while the client hasn't taken its earlier answers.
    private func takePlace() async {
        if places > 0 { places -= 1 } else { await withCheckedContinuation { queued.append($0) } }
    }
    private func leavePlace() {
        if queued.isEmpty { places += 1 } else { queued.removeFirst().resume() }
    }

    /// The client is gone, and with it everybody who could say how its scripts end.
    private func close() async {
        isClosed = true
        let gone = JobRun.Outcome.failed("The terminal that ran it was closed")
        for id in turns {
            guard let script = scripts[id] else {
                await engine.endTurn(id, gone)
                continue
            }
            // The script may go on without it, and then it still uses the Mac.
            Task { [engine] in
                while ProcessTable.identity(of: script.pid) == script {
                    try? await Task.sleep(for: .seconds(1))
                }
                await engine.endTurn(id, gone)
            }
        }
        turns = []
        for key in steps { await engine.leaveStep(key) }
        guard !steps.isEmpty, let caller, let program = await engine.stepProgram(of: caller) else { return }
        // Usually it is over as well. If not, the engine looks after it.
        for _ in 0..<20 {
            if ProcessTable.identity(of: program.pid) != program { return await engine.stepEnded(program) }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: Questions

    func answer(_ line: Data) async -> Data {
        var id: Int?
        let problem: Problem
        do {
            let envelope = try Wire.envelope(of: line)
            id = envelope.id
            return try await answer(envelope, line)
        } catch let refusal as BullpenProtocol.Refusal {
            id = refusal.id
            problem = refusal.problem
        } catch let found as Problem {
            problem = found
        } catch let refusal as Engine.Refusal {
            problem = Problem(.notPossibleNow, refusal.description)
        } catch {
            problem = Problem(.internalError, "Bullpen can't do that right now: \(error)")
        }
        return (try? Wire.line(refusing: id, because: problem)) ?? Data()
    }

    private func answer(_ envelope: Wire.Envelope, _ line: Data) async throws -> Data {
        func reply<A: Ask>(_ type: A.Type, _ work: (A) async throws -> A.Answer) async throws -> Data {
            let ask = try Wire.ask(type, from: line)
            return try Wire.line(answering: envelope.id, with: try await work(ask))
        }
        switch envelope.ask {
        case AboutAsk.name:
            return try await reply(AboutAsk.self) { _ in
                .init(
                    version: Bullpen.version, process: getpid(),
                    isOnTrial: await engine.isOnTrial ? true : nil)
            }
        case UpdateAsk.name:
            return try await reply(UpdateAsk.self) { ask in
                if ask.isCalledOff == true {
                    await engine.endUpdate()
                    return .init(waitsFor: [])
                }
                return .init(waitsFor: try await reports(await engine.prepareUpdate()))
            }
        case UpdatesAsk.name: return try await reply(UpdatesAsk.self) { try await updates($0) }
        case StatusAsk.name: return try await reply(StatusAsk.self) { _ in try await status() }
        case ShowAsk.name:
            return try await reply(ShowAsk.self) { ask in
                let job = try find(ask.job)
                var report = try await engine.report(
                    job, isDetailed: true, everyFrame: ask.everyFrame == true,
                    plan: try await engine.finishPlan(), log: workshop.log)
                if ask.again == true { report.again = try await again(job, report) }
                return report
            }
        case LogAsk.name: return try await reply(LogAsk.self) { try log($0) }
        case AddAsk.name: return try await reply(AddAsk.self) { try await add($0) }
        case PresetsAsk.name: return try await reply(PresetsAsk.self) { try presets($0) }
        case PluginsAsk.name: return try await reply(PluginsAsk.self) { try await plugins($0) }
        case SpaceAsk.name:
            return try await reply(SpaceAsk.self) { _ in
                try await space.list(keep: await engine.spaceToKeep)
            }
        case TrashAsk.name:
            return try await reply(TrashAsk.self) { ask in
                let job = try find(ask.job)
                guard ask.sender.owns(job.request.sender) else {
                    throw Problem(
                        .needsApproval,
                        "Job \(job.id) belongs to \(ask.sender.words(for: job.request.sender)). Only they or the owner of this Mac can move its frames to the Trash"
                    )
                }
                try await engine.beginTrash(job.id)
                do {
                    let answer = try await space.trash(job, onlyReplaced: ask.onlyReplaced == true)
                    await engine.endTrash(job.id)
                    return answer
                } catch {
                    await engine.endTrash(job.id)
                    throw error
                }
            }
        case RerenderAsk.name: return try await reply(RerenderAsk.self) { try await rerender($0) }
        case MarkAsk.name: return try await reply(MarkAsk.self) { try mark($0) }
        case FramesAsk.name:
            return try await reply(FramesAsk.self) { ask in
                try await engine.frames(of: ask.job, since: ask.since)
            }
        case VersionsAsk.name:
            return try await reply(VersionsAsk.self) { ask in
                .init(versions: try await FrameVersions(store: store).list(try find(ask.job), ask.frame))
            }
        case FindAsk.name: return try await reply(FindAsk.self) { try await find($0.text) }
        case HistoryAsk.name: return try await reply(HistoryAsk.self) { try await history($0) }
        case RemoveAsk.name: return try await reply(RemoveAsk.self) { try remove($0) }
        case PreviewAsk.name:
            return try await reply(PreviewAsk.self) { ask in
                let (request, _) = try await request(ask.job)
                let placement = try real(ask.job.placement ?? .automatic)
                // Until the owner allows a place ahead of others, it waits in its usual one.
                let other = try await overtaken(by: nil, at: placement, asking: ask.job.sender)
                var answer = try await engine.preview(request, at: other == nil ? placement : .automatic)
                answer.framesThere = await framesThere(request)?.sentence
                answer.folderProblem = try sharedFolder(request)
                answer.afterwardsProblem = await workshop.problemAfterwards(request)
                return answer
            }
        case ControlAsk.name: return try await reply(ControlAsk.self) { try await control($0) }
        case PriorityAsk.name:
            return try await reply(PriorityAsk.self) { ask in
                let job = try find(ask.job)
                guard !job.state.hasEnded else {
                    throw Problem(.notPossibleNow, "\(job.request.name) has ended already")
                }
                let placement = try real(ask.placement)
                guard ask.sender.owns(job.request.sender) else {
                    // The question names the first one it would pass, whoever that belongs to.
                    let other = try await engine.overtaken(by: job.id, at: placement) { _ in true }
                    throw try requests.ask(
                        .move, job, to: placement, ahead: other, by: ask.sender, why: ask.why)
                }
                if let other = try await overtaken(by: job.id, at: placement, asking: ask.sender) {
                    throw try requests.ask(
                        .move, job, to: placement, ahead: other, by: ask.sender, why: ask.why)
                }
                try await engine.place(ask.job, placement, byOwner: ask.sender.isPerson == true)
                return try await report(ask.job)
            }
        case RequestsAsk.name: return try await reply(RequestsAsk.self) { _ in try await requests.list() }
        case AnswerRequestAsk.name:
            return try await reply(AnswerRequestAsk.self) { ask in
                // One at a time, so that two answers at the same moment do it once.
                guard await engine.beginAnswer(ask.request) else {
                    throw Problem(.notPossibleNow, "Request \(ask.request) is being answered already")
                }
                do {
                    let answer = try await requests.answer(ask) { try await self.perform($0) }
                    await engine.endAnswer(ask.request)
                    return answer
                } catch {
                    await engine.endAnswer(ask.request)
                    throw error
                }
            }
        case NoteAsk.name:
            return try await reply(NoteAsk.self) { ask in
                let job = try changeable(ask.job, by: ask.sender, to: "change its note")
                try check(note: ask.note)
                // Looked at in the same step, because somebody else may be writing one right now.
                try store.change(job.id) { job in
                    guard ask.replaces.map({ $0 == job.request.note ?? "" }) ?? true else {
                        throw Problem(.noteChanged, "The note on job \(ask.job) has changed in the meantime")
                    }
                    job.request.note = ask.note.isEmpty ? nil : ask.note
                }
                return try await report(ask.job)
            }
        case ImageAsk.name: return try await reply(ImageAsk.self) { try await image($0) }
        case SeriesAsk.name: return try await reply(SeriesAsk.self) { try await series($0) }
        case SettingsAsk.name: return try await reply(SettingsAsk.self) { try await settings($0) }
        case MacAsk.name: return try await reply(MacAsk.self) { try await mac($0) }
        case IssuesAsk.name: return try await reply(IssuesAsk.self) { _ in try issues() }
        case TurnAsk.name: return try await reply(TurnAsk.self) { try await turn($0) }
        case TurnInsideAsk.name: return try await reply(TurnInsideAsk.self) { try await turn(inside: $0) }
        case TurnWaitAsk.name:
            return try await reply(TurnWaitAsk.self) { ask in
                try await mustOwn(ask.job)
                return .init(mayRun: try await run(of: ask.job)?.itsTurn() ?? false)
            }
        case TurnStartedAsk.name:
            return try await reply(TurnStartedAsk.self) { ask in
                try await mustOwn(ask.job)
                await engine.keep(filesChanged: ask.filesChanged, of: ask.job)
                if let script = ProcessTable.identity(of: ask.process) {
                    scripts[ask.job] = script
                    try await engine.scriptStarted(ask.job, script)
                }
                return try await report(ask.job)
            }
        case TurnCheckpointAsk.name:
            return try await reply(TurnCheckpointAsk.self) { ask in
                let table = caller == nil ? nil : ProcessTable.now()
                let ancestors = Set(caller.flatMap { table?.ancestors(of: $0.pid) } ?? [])
                if let mayRun = try await engine.checkpoint(ask.job, from: ancestors) {
                    return .init(mayRun: mayRun)
                }
                // Says why, unless it was cancelled.
                _ = try await run(of: ask.job)
                return .init(mayRun: false)
            }
        case TurnCancelledAsk.name:
            return try await reply(TurnCancelledAsk.self) { ask in
                try await mustOwn(ask.job)
                return .init(mayRun: try await run(of: ask.job)?.cancelled() == false)
            }
        case TurnEndAsk.name:
            return try await reply(TurnEndAsk.self) { ask in
                try await mustOwn(ask.job)
                turns.remove(ask.job)
                await engine.keep(filesChanged: ask.filesChanged, of: ask.job)
                await engine.endTurn(
                    ask.job,
                    ask.exitCode == 0 ? .finished : .failed("The script ended with code \(ask.exitCode)"))
                return try await report(ask.job)
            }
        default: throw Problem(.unknownAsk, "This version of Bullpen doesn't know \"\(envelope.ask ?? "")\"")
        }
    }

    // MARK: Jobs

    private func find(_ id: JobID) throws -> JobRecord {
        guard let job = try store.job(id) else { throw Problem(.noSuchJob, "There is no job \(id)") }
        return job
    }

    private func report(_ id: JobID, isDetailed: Bool = false) async throws -> JobReport {
        try await engine.report(
            try find(id), isDetailed: isDetailed, plan: try await engine.finishPlan(), log: workshop.log)
    }

    /// Of several jobs, with one question for all of their images.
    private func reports(_ jobs: some Collection<JobRecord>, plan: FinishPlan? = nil) async throws
        -> [JobReport]
    {
        let images = try store.newestImages(of: jobs.map(\.id))
        var reports: [JobReport] = []
        for job in jobs {
            reports.append(try await engine.report(job, images: images, plan: plan, log: workshop.log))
        }
        return reports
    }

    private func status() async throws -> StatusAsk.Answer {
        var (rendering, waiting): ([JobReport], [(place: Int, report: JobReport)]) = ([], [])
        let plan = try await engine.finishPlan()
        let (queue, last) = (try store.queue(), try store.history(limit: 10))
        let images = try store.newestImages(of: (queue + last).map(\.id))
        for job in queue {
            let report = try await engine.report(job, images: images, plan: plan, log: workshop.log)
            if report.state == .rendering {
                rendering.append(report)
            } else {
                waiting.append((await engine.line(of: job.id) ?? .max, report))
            }
        }
        var ended: [JobReport] = []
        for job in last {
            ended.append(try await engine.report(job, images: images, log: workshop.log))
        }
        var answer = StatusAsk.Answer(
            rendering: rendering,
            line: waiting.sorted { ($0.place, $0.report.job) < ($1.place, $1.report.job) }.map(\.report),
            ended: ended)
        let finish = plan.finish.values
        let others = answer.rendering.count + answer.line.count - finish.count
        if !finish.isEmpty || others > 0 {
            answer.finish = .init(
                earliest: finish.map(\.lowerBound).max(), latest: finish.map(\.upperBound).max(),
                unknownJobs: max(0, others))
        }
        let open = try store.openRequests().compactMap(requests.shown)
        answer.requests = open.isEmpty ? nil : open
        return answer
    }

    private static let mostLines = 5000

    private func log(_ ask: LogAsk) throws -> LogAsk.Answer {
        _ = try find(ask.job)
        let lines = try store.events(of: ask.job, after: ask.after ?? 0)
        return .init(
            lines: lines.prefix(Self.mostLines).map {
                .init(number: $0.number, at: $0.at, kind: $0.kind.rawValue, text: $0.text)
            }, isCut: lines.count > Self.mostLines ? true : nil)
    }

    /// Only the sender of a job and the owner of the Mac may change it.
    private func changeable(_ id: JobID, by sender: Sender, to change: String) throws -> JobRecord {
        let job = try find(id)
        guard sender.owns(job.request.sender) else {
            throw Problem(
                .needsApproval,
                "Job \(id) belongs to \(sender.words(for: job.request.sender)). Only they or the owner of this Mac can \(change)"
            )
        }
        return job
    }

    private func image(_ ask: ImageAsk) async throws -> JobReport {
        let job = try find(ask.job)
        // A command that Bullpen runs can't tell who submitted it, and its images are still those of its job.
        var isOwn = false
        if let caller { isOwn = await programs(around: caller, in: job.id) != nil }
        if !isOwn { _ = try changeable(job.id, by: ask.sender, to: "give it an image") }
        // A time ahead of the clock would keep it forever.
        try store.add(ask, type: try Self.check(ask), at: min(ask.at, Date()))
        return try await report(job.id)
    }

    private func series(_ ask: SeriesAsk) async throws -> SeriesAsk.Answer {
        let job = try find(ask.job)
        let same = try store.everyJob().reversed().filter {
            $0.findings.isRemoved != true && Self.isSeries(job, $0)
        }
        let plan = try await engine.finishPlan()
        let images = try store.newestImages(of: same.map(\.id))
        var found: [JobReport] = []
        for job in same {
            let report = try await engine.report(job, images: images, plan: plan, log: workshop.log)
            if Self.hasSomethingToSee(report) { found.append(report) }
            if found.count == Self.mostInSeries { break }
        }
        return .init(jobs: found)
    }

    /// Behind a job that has ended is the top of the line, so that is what is kept, and what a request says.
    private func real(_ placement: Placement) throws -> Placement {
        guard case .byHand(.after(let other)) = placement else { return placement }
        return try find(other).state.hasEnded ? .byHand(.next) : placement
    }

    /// The job of somebody else that this place would go ahead of. An agent sorts only its own jobs as it likes.
    private func overtaken(by id: JobID?, at placement: Placement, asking sender: Sender) async throws
        -> JobRecord?
    {
        guard sender.isPerson != true else { return nil }
        return try await engine.overtaken(by: id, at: placement) { !sender.owns($0.request.sender) }
    }

    /// Does what the owner has allowed.
    private func perform(_ request: Store.RequestRecord) async throws {
        let owner = Sender(name: "You", isPerson: true)
        if request.kind == .update, let version = request.version, let updates {
            try await updates.install(version)
        } else if let action = request.kind.action {
            _ = try await control(ControlAsk(job: request.job, action: action, sender: owner))
        } else if request.kind == .rerender, let frames = request.frames {
            try await engine.rerender(request.job, frames)
        } else if request.kind == .move, let placement = request.placement {
            try await engine.place(request.job, placement, byOwner: true)
        } else {
            throw Problem(
                .notPossibleNow, "This version of Bullpen doesn't know what request \(request.id) asks for")
        }
    }

    private func updates(_ ask: UpdatesAsk) async throws -> UpdateReport {
        guard let updates else {
            throw Problem(.notPossibleNow, "This service doesn't know its own releases")
        }
        if ask.looks == true { await updates.look() }
        if let version = ask.installs {
            guard let sender = ask.sender else { throw Problem(.badRequest, "Say who asks for the update") }
            // An owner shouldn't be asked for something that can't be done.
            try await updates.check(version)
            guard sender.isPerson == true else {
                throw try requests.ask(update: version, by: sender, why: ask.why)
            }
            try await updates.install(version)
        }
        if ask.callsOff == true {
            guard ask.sender?.isPerson == true else {
                throw Problem(.needsApproval, "Only the owner of this Mac can cancel an update")
            }
            try await updates.callOff()
        }
        return await updates.report(looksDaily: await engine.settings.looksForUpdates)
    }

    /// By number, or the newest one that rendered into a folder. A shot may come from several jobs there, so one that has
    /// all of these frames goes first.
    private func find(_ id: JobID?, in folder: String?, with frames: FrameSet? = nil) throws -> JobRecord {
        if let id { return try find(id) }
        guard let folder else { throw Problem(.badRequest, "Say which job, or which folder") }
        func real(_ path: String) -> [String] { URL(filePath: path).resolvingSymlinksInPath().pathComponents }
        let place = real(folder)
        let jobs = try store.everyJob().filter {
            guard $0.startedAt != nil, !$0.isWhole, let its = $0.findings.folder ?? $0.request.folder else {
                return false
            }
            return its == folder || real(its) == place
        }
        let whole = try frames.flatMap { frames in
            try jobs.last { try frames.subtracting(rendered($0.id)).isEmpty }
        }
        guard let found = whole ?? jobs.last else {
            throw Problem(
                .noSuchJob,
                "Bullpen didn't render into \(folder), so it doesn't know how. Use your own command for those frames"
            )
        }
        return found
    }

    /// Finished or failed.
    private func rendered(_ job: JobID) throws -> FrameSet {
        FrameSet(try store.frames(of: job).map(\.frame))
    }

    private func rerender(_ ask: RerenderAsk) async throws -> JobReport {
        let job = try find(ask.job, in: ask.folder, with: ask.frames)
        guard !job.isWhole, !job.request.isTurn else {
            throw Problem(
                .notPossibleNow,
                "\(job.request.name) runs as one command, so single frames can't be re-rendered")
        }
        // A marked frame can be gone since.
        let frames = try ask.frames ?? store.marked(of: job.id).intersection(rendered(job.id))
        guard !frames.isEmpty else {
            throw Problem(.badRequest, "No frames are marked, so say which ones to re-render")
        }
        guard ask.sender.owns(job.request.sender) else {
            throw try requests.ask(.rerender, job, frames: frames, by: ask.sender, why: ask.why)
        }
        try await engine.rerender(job.id, frames)
        return try await report(job.id, isDetailed: true)
    }

    private func mark(_ ask: MarkAsk) throws -> MarkAsk.Answer {
        let job = try find(ask.job, in: ask.folder, with: ask.frames)
        if let isMarked = ask.isMarked {
            guard ask.sender.owns(job.request.sender) else {
                throw Problem(
                    .needsApproval, "Job \(job.id) belongs to \(job.request.sender.name), and so do its marks"
                )
            }
            if isMarked {
                guard let frames = ask.frames, frames.count <= 100_000 else {
                    throw Problem(.badRequest, "Say which frames to mark")
                }
                let others = frames.subtracting(try rendered(job.id))
                guard others.isEmpty else {
                    throw Problem(
                        .badRequest,
                        "\(job.request.name) has no finished \(others.count == 1 ? "frame" : "frames") \(others)"
                    )
                }
                try store.mark(frames, of: job.id)
            } else {
                try store.unmark(try ask.frames ?? store.marked(of: job.id), of: job.id)
            }
        }
        return .init(job: job.id, name: job.request.name, marked: try store.marked(of: job.id))
    }

    private func control(_ ask: ControlAsk) async throws -> JobReport {
        let job = try find(ask.job)
        guard ask.sender.owns(job.request.sender) else {
            // What can't be done anyway needs nobody to decide.
            if let problem = await problem(with: ask.action, job) { throw problem }
            if [.resume, .resumeReplacing].contains(ask.action), await !engine.canResume(job) {
                throw Problem(.notPossibleNow, "\(job.request.name) isn't paused")
            }
            throw try requests.ask(.init(ask.action), job, by: ask.sender, why: ask.why)
        }
        if let problem = await problem(with: ask.action, job) { throw problem }
        switch ask.action {
        case .pause: try await engine.pause(ask.job)
        case .resume, .resumeReplacing:
            try await engine.resume(ask.job, replacing: ask.action == .resumeReplacing)
        case .cancel:
            let why = ask.why.flatMap { $0.isEmpty ? nil : $0 }
            guard why?.count ?? 0 <= 1000 else {
                throw Problem(.badRequest, "A reason can have up to 1,000 characters")
            }
            try await engine.cancel(ask.job, why: why)
        case .stopAfterFrame: try await engine.stop(ask.job)
        case .approve:
            let scene = await engine.scene(sinceTestsOf: ask.job)
            if case .unreadable(let file) = scene {
                throw Problem(
                    .notPossibleNow,
                    "\(file) is missing or can't be read, so the rest of \(job.request.name) can't render. Put it back or connect its drive, then approve again"
                )
            }
            if ask.evenIfChanged != true, scene == .changed {
                let tests = job.request.testFrames ?? FrameSet()
                throw Problem(
                    .sceneChanged,
                    "The scene, or a file it uses, has changed since the test frames of \(job.request.name) were rendered. If you go on, the rest will render from the new version. For new test frames:  bullpen rerender \(ask.job) \(tests). To approve it anyway:  bullpen approve \(ask.job) --changed-scene"
                )
            }
            try await engine.approve(ask.job)
        }
        return try await report(ask.job)
    }

    /// Frames that were rendered and aren't in the output folder any more. None if the whole folder is gone, because then
    /// it may only be on a drive that isn't connected.
    private func missing(of job: JobRecord) async -> FrameSet {
        guard let folder = job.findings.folder ?? job.request.folder,
            let done = try? store.frames(of: job.id).filter({ $0.state == .done })
        else { return FrameSet() }
        // Bullpen knows about those that it moved to the Trash.
        let trashed = FrameSet(done.filter(\.files.isEmpty).map(\.frame))
        let found = await DriveWork.shared.run(in: "Frames \(folder)", patience: .seconds(3), wait: .init()) {
            _ in
            func isThere(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
            guard isThere(folder) else { return FrameSet() }
            return FrameSet(
                done.filter {
                    !$0.files.allSatisfy { isThere((folder as NSString).appendingPathComponent($0)) }
                }.map(\.frame))
        }
        return trashed.union((try? found?.get()) ?? FrameSet())
    }

    private func problem(with action: ControlAsk.Action, _ job: JobRecord) async -> Problem? {
        func refuse(_ why: String) -> Problem { Problem(.notPossibleNow, "\(job.request.name) \(why)") }
        switch action {
        case .pause, .cancel, .stopAfterFrame:
            return job.state.hasEnded ? refuse("has ended already") : nil
        case .resume, .resumeReplacing:
            if job.state == .finished {
                // These have no frames of their own to render again.
                if job.isWhole || job.request.isTurn { return refuse("is completed") }
                // Its frames may have been moved on purpose, so nothing renders again by itself.
                let gone = await missing(of: job)
                let frames = gone.isEmpty ? "<frames>" : "\(gone)"
                return refuse(
                    (gone.isEmpty
                        ? "is completed. To render some of its frames again:"
                        : "is completed, and \(gone.count == 1 ? "frame \(gone) isn't" : "frames \(gone) aren't") in the output folder any more. To render \(gone.count == 1 ? "it" : "them") again:")
                        + "  bullpen rerender \(job.id) \(frames)")
            }
            if job.request.isTurn, job.state.hasEnded {
                return refuse("ran in a terminal of its own. Start it there again")
            }
            return job.state == .needsApproval ? refuse("needs approval first") : nil
        case .approve: return job.state == .needsApproval ? nil : refuse("has no test frames to approve")
        }
    }

    // MARK: New jobs

    /// What its sender should know if a job that hasn't ended saves the same frames into a folder of this one. Parts of a
    /// sequence often go into one folder on purpose, so jobs without a frame in common are fine.
    private func sharedFolder(_ request: JobRecord.Request, besides id: JobID? = nil) throws -> String? {
        func places(_ folders: [String?]) -> Set<[String]> {
            Set(folders.compactMap(\.self).map { URL(filePath: $0).standardized.pathComponents })
        }
        let mine = places([request.folder, request.copyTo])
        guard !mine.isEmpty else { return nil }
        let other = try store.queue().first { job in
            guard job.id != id, !job.state.hasEnded, !job.request.isTurn, !job.isWhole,
                !mine.isDisjoint(
                    with: places([job.findings.folder ?? job.request.folder, job.request.copyTo]))
            else { return false }
            guard let own = request.frames, let its = job.request.frames else { return true }
            return own.subtracting(its).count < own.count
        }
        return other.map { other in
            let name = "\(other.request.name), job \(other.id), hasn't ended and uses the same folder"
            let isForFrames = !places([request.folder]).isDisjoint(
                with: places([other.findings.folder ?? other.request.folder]))
            // Nothing is ever replaced there, and what happens instead isn't the same.
            return isForFrames
                ? "\(name). If their frames have the same names, one of the two has to wait for your answer"
                : "\(name) for copies. If their frames have the same names, some copies can't be made"
        }
    }

    private func add(_ ask: AddAsk) async throws -> JobReport {
        let (request, usual) = try await request(ask)
        let placement = try real(ask.placement ?? .automatic)
        let other = try await overtaken(by: nil, at: placement, asking: ask.sender)
        if other != nil { try requests.check(.move, nil, to: placement, by: ask.sender, why: ask.why) }
        let there = await framesThere(request)
        // It can wait in its usual place until somebody has decided.
        let job = try await engine.add(
            request, placement: other == nil ? placement : .automatic, usual: usual)
        if let there {
            try store.change(job.id) { $0.findings.framesThere = $0.findings.framesThere ?? there }
        }
        var report = try await report(job.id, isDetailed: true)
        let problems = [
            try sharedFolder(request, besides: job.id), await workshop.problemAfterwards(request),
        ].compactMap(\.self)
        if !problems.isEmpty {
            let others = report.details?.warnings ?? []
            report.details?.warnings = others + problems
        }
        if let other {
            report.request = try requests.keep(
                .move, job, to: placement, ahead: other, by: ask.sender, why: ask.why
            ).id
        }
        return report
    }

    /// Pictures that are in the output folder already, as far as that is known before the job starts. `nil` if the drive
    /// takes its time, because nobody should wait for this.
    private func framesThere(_ request: JobRecord.Request) async -> FramesThere? {
        guard !request.replaces, let folder = request.folder, let frames = request.frames else { return nil }
        let output = URL(filePath: folder, directoryHint: .isDirectory)
        let found = await DriveWork.shared.run(in: output, patience: .seconds(1), wait: .init()) {
            FramesThere.of(frames.union(request.testFrames ?? FrameSet()), in: output)
        }
        return (try? found?.get()).flatMap(\.self)
    }

    /// What a job is asked to be, or why it can't be that. With the usual place if its folder comes from there, because
    /// other jobs may get one there as well before this one is in the queue.
    private func request(_ ask: AddAsk) async throws -> (JobRecord.Request, UsualPlace?) {
        guard let program = ask.command.first, !program.isEmpty else {
            throw Problem(.badRequest, "There is no command to run")
        }
        guard ask.directory.hasPrefix("/"), ask.folder?.hasPrefix("/") ?? true else {
            throw Problem(.badRequest, "Use absolute folder paths starting with /")
        }
        try check(command: ask.command, name: ask.name, note: ask.note, ask.expectedSeconds, ask.memoryBytes)
        var ask = ask
        var earlierProject: String?
        if let like = ask.like {
            // Whoever could use the variables of a job could also print them.
            let earlier = try changeable(like, by: ask.sender, to: "submit it again")
            try checkAgain(earlier)
            ask.environment.merge(earlier.request.environment) { named, _ in named }
            earlierProject = earlier.request.project
        }
        var blender: BlenderCommand?
        if ask.frameCommand == nil, BlenderCommand.isBlender(ask.command) {
            do throws(BlenderCommand.Problem) { blender = try BlenderCommand(ask.command) } catch {
                // A script of its own may render. It runs as one piece.
                guard error == .noFramesAsked else { throw Problem(.badRequest, error.sentence) }
            }
        }
        var usual: UsualPlace?
        if ask.folder == nil, blender?.namesOutput == false || ask.frameCommand != nil {
            usual = try await usualPlace(for: ask)
            ask.folder = try usual?.folder(beside: store.everyJob(), now: Date())
        }
        if let frameCommand = ask.frameCommand {
            if let problem = CommandWorker.problem(with: frameCommand) { throw Problem(.badRequest, problem) }
            guard ask.frames != nil else {
                throw Problem(.badRequest, "A command for one frame needs to know which frames to render")
            }
            guard ask.folder != nil else {
                throw Problem(.badRequest, "A command for one frame needs an output folder")
            }
        }
        let plugin = ask.frameCommand == nil ? workshop.plugins.plugin(for: ask.command) : nil
        if blender == nil, ask.frameCommand == nil, plugin == nil {
            for (value, name) in [
                (ask.frames, "a frame range"), (ask.testFrames, "test frames"),
                (ask.firstFrames, "first frames"),
                (ask.everyNth.map { FrameSet([$0]) }, "an order of frames"),
                (ask.restInBackground == true ? FrameSet() : nil, "a place for the rest"),
                (ask.copyTo.map { _ in FrameSet() }, "a folder for copies"),
            ] where value != nil {
                throw Problem(
                    .badRequest,
                    "This runs as one command. To use \(name), also give the command for a single frame"
                )
            }
        }
        try check(waitsFor: ask.waitsFor)
        var request = JobRecord.Request(
            name: ask.name ?? Self.name(for: ask.command), command: ask.command, directory: ask.directory,
            environment: ask.environment, sender: ask.sender, folder: ask.folder,
            frames: ask.frames ?? blender?.frames, frameCommand: ask.frameCommand, testFrames: ask.testFrames,
            firstFrames: ask.firstFrames, workload: ask.workload ?? workload(of: ask.command),
            memoryBytes: ask.memoryBytes, expectedSeconds: ask.expectedSeconds, waitsFor: ask.waitsFor ?? [],
            allowPauses: ask.allowPauses ?? true, note: ask.note)
        request.replaces = ask.replaces ?? false
        try check(inputs: ask.inputs)
        request.inputs = ask.inputs
        (request.like, request.earlierProject) = (ask.like, earlierProject)
        request.plugin = plugin?.name
        if let every = ask.everyNth {
            guard 2...10_000 ~= every else {
                throw Problem(.badRequest, "Every nth frame takes a number from 2 to 10,000, such as 10")
            }
            request.everyNth = every
        }
        if let copies = ask.copyTo {
            guard copies.hasPrefix("/") else {
                throw Problem(.badRequest, "Use absolute folder paths starting with /")
            }
            guard copies != ask.folder else {
                throw Problem(.badRequest, "Choose a different folder for the frame copies")
            }
            request.copyTo = copies
        }
        if let command = ask.afterwards {
            guard let program = command.first, !program.isEmpty else {
                throw Problem(.badRequest, "The command for the end of the job is empty")
            }
            try check(command: command, name: nil, note: nil, nil, nil)
            request.afterwards = command
        }
        if ask.restInBackground == true {
            guard ask.testFrames != nil || ask.firstFrames != nil || ask.everyNth != nil else {
                throw Problem(
                    .badRequest, "Say which frames come first, so that Bullpen knows what the rest is")
            }
            request.restInBackground = true
        }
        return (request, usual)
    }

    /// Where the owner wants the frames of a job that names no folder. `nil` if that is up to the scene.
    private func usualPlace(for ask: AddAsk) async throws -> UsualPlace? {
        let settings = await engine.settings
        let project = Self.project(of: ask.command, in: ask.directory)
        guard let home = settings.home(project: project) else { return nil }
        var place = UsualPlace(
            settings: settings, home: home, name: ask.name ?? Self.name(for: ask.command), found: [])
        if settings.folderName == .version { place.found = try await names(in: home) }
        return place
    }

    /// The folder of the scene, or the one that the command runs in.
    private static func project(of command: [String], in directory: String) -> String {
        CommandLineText.scene(of: command).map {
            (JobOptions.whole($0, in: directory) as NSString).deletingLastPathComponent
        }
            ?? directory
    }

    /// What is in the folder that holds the folders of jobs. None if a job would make that folder first.
    private func names(in home: String) async throws -> Set<String> {
        func unknown(_ why: String) -> Problem {
            Problem(
                .notPossibleNow,
                "\(why), so the number of the next version isn't known. Name an output folder, or try again later"
            )
        }
        let name = (home as NSString).lastPathComponent
        let found = await DriveWork.shared.run(
            in: URL(filePath: home, directoryHint: .isDirectory), patience: .seconds(3), wait: .init()
        ) { () -> [String]? in
            do { return try FileManager.default.contentsOfDirectory(atPath: home) } catch CocoaError
                .fileReadNoSuchFile
            {
                let parts = home.split(separator: "/")
                // The job makes the folder, and not the drive.
                return parts.first == "Volumes" && parts.count > 1
                    && !FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])") ? nil : []
            }
        }
        switch found {
        case nil: throw unknown("The drive with \(name) doesn't answer")
        case .success(nil): throw unknown("The drive with \(name) isn't connected")
        case .success(let names?): return Set(names)
        case .failure: throw unknown("\(name) can't be read")
        }
    }

    // MARK: The same job again

    private func checkAgain(_ job: JobRecord) throws {
        guard !job.request.isTurn else {
            throw Problem(
                .notPossibleNow,
                "Job \(job.id) ran in a terminal of its own with bullpen turn, so only that terminal can start it again"
            )
        }
    }

    /// What the job was added with. What follows from the command is left out, so that it also fits a changed one.
    private func again(_ job: JobRecord, _ report: JobReport) async throws -> JobReport.Again {
        try checkAgain(job)
        let request = job.request
        let command = request.frameCommand ?? request.command
        var options = JobOptions()
        options.name = request.name == Self.name(for: command) ? nil : request.name
        options.to = request.folder
        let scene = request.frameCommand == nil ? try? BlenderCommand(command) : nil
        options.frames = request.frames == scene?.frames ? nil : request.frames.map { "\($0)" }
        options.testFrames = request.testFrames.map { "\($0)" }
        options.firstFrames = request.firstFrames.map { "\($0)" }
        // Once the rest has its own place, only that says that it was to have one.
        let early = job.findings.earlyPlacement
        options.every = request.everyNth
        options.restInBackground = early == nil ? request.restInBackground : true
        options.copyTo = request.copyTo
        options.then = request.afterwards.map {
            JobOptions.whole(command: CommandLineText.quoted($0), in: request.directory)
        }
        let placement = try real(early ?? job.placement)
        options.priority = placement == .automatic ? nil : placement.description
        options.estimate = request.expectedSeconds.map {
            $0 == $0.rounded() ? Amount.text(seconds: $0) : "\($0)s"
        }
        options.memory = request.memoryBytes.map { TypedAmount.text($0, step: 1024) }
        if request.workload != workload(of: command) {
            (options.cpu, options.gpu) = request.workload == .cpu ? (true, nil) : (nil, true)
        }
        options.noPauses = request.allowPauses ? nil : true

        var again = JobReport.Again(command: command, directory: request.directory, options: options)
        let variables = request.environment.keys.filter { $0 != "PATH" }.sorted()
        again.variables = variables.isEmpty ? nil : variables
        let found = Set(CommandLineText.files(in: command, from: request.directory))
        let named = (request.inputs ?? []).map(\.file).filter { !found.contains($0) }
        again.inputs = named.isEmpty ? nil : named
        let waitsFor = try request.waitsFor.filter { try store.job($0)?.state.hasEnded == false }
        again.waitsFor = waitsFor.isEmpty ? nil : waitsFor
        again.isSavingFrames = job.state.hasEnded || job.isWhole ? nil : true
        if let folder = report.folder {
            if await isUsed(folder, by: job, report) { again.nextFolder = await nextFolder(after: folder) }
        } else if again.isSavingFrames == true {
            let project = Self.project(of: command, in: request.directory)
            again.otherFolder = await freeFolder(in: project, for: Settings.folderName(for: request.name))
        }
        if let copies = request.copyTo {
            again.nextCopies = await nextFolder(after: copies, besides: again.nextFolder)
        }
        return again
    }

    /// Whether frames of the job are in the folder, or will be.
    private func isUsed(_ folder: String, by job: JobRecord, _ report: JobReport) async -> Bool {
        guard !job.isWhole else { return false }
        guard job.state.hasEnded else { return true }
        guard let frames = job.frames, report.framesDone ?? 0 > 0 else { return false }
        let output = URL(filePath: folder, directoryHint: .isDirectory)
        let last = report.latestFrame?.file
        let found = await DriveWork.shared.run(in: output, patience: .seconds(3), wait: .init()) {
            last.map { FileManager.default.fileExists(atPath: $0) } == true
                || FramesThere.of(frames, in: output) != nil
        }
        // Without an answer they count as there.
        return (try? found?.get()) ?? true
    }

    /// A folder beside this one that nobody uses.
    /// - Parameter other: Another folder that the same job gets.
    private func nextFolder(after folder: String, besides other: String? = nil) async -> String? {
        let path = JobOptions.whole(folder, in: "/") as NSString
        return await freeFolder(
            in: path.deletingLastPathComponent, for: FolderVersion.base(of: path.lastPathComponent),
            besides: other)
    }

    /// A folder with a version number that nobody uses. `nil` if nothing can be made there, such as beside a whole drive,
    /// or if nobody knows what is there.
    private func freeFolder(in home: String, for name: String, besides other: String? = nil) async -> String?
    {
        let canMake = await DriveWork.shared.run(
            in: URL(filePath: home, directoryHint: .isDirectory), patience: .seconds(3), wait: .init()
        ) { [isWritable] in isWritable(home) }
        guard (try? canMake?.get()) == true, let names = try? await names(in: home),
            let jobs = try? store.everyJob()
        else { return nil }
        let taken = names.union(FolderVersion.folders(of: jobs, in: home))
            .union(FolderVersion.names(of: [other].compactMap(\.self), in: home))
        return (home as NSString).appendingPathComponent(FolderVersion.next(of: name, taken: taken))
    }

    private func check(waitsFor: [JobID]?) throws {
        for id in waitsFor ?? [] { _ = try find(id) }
    }

    /// What a job carries is read by everybody who asks about it, so it has to stay readable.
    private func check(
        command: [String], name: String?, note: String?, _ seconds: Double?, _ memory: Int64?
    ) throws {
        guard command.reduce(0, { $0 + $1.utf8.count }) <= 100_000 else {
            throw Problem(.badRequest, "The command is too long. Put it into a script")
        }
        guard name?.count ?? 0 <= 200 else {
            throw Problem(.badRequest, "A name can have up to 200 characters")
        }
        try check(note: note)
        guard seconds.map({ $0 > 0 && $0 < 1e9 }) ?? true else {
            throw Problem(.badRequest, "The estimate isn't a time that a job can take")
        }
        guard memory.map({ $0 > 0 && $0 < 1 << 50 }) ?? true else {
            throw Problem(.badRequest, "The memory isn't an amount that a job can use")
        }
    }

    private func check(inputs: [InputFile]?) throws {
        guard inputs?.count ?? 0 <= InputFile.most else {
            throw Problem(.badRequest, "A job can have up to \(InputFile.most) input files")
        }
        guard inputs?.allSatisfy({ $0.file.hasPrefix("/") && $0.file.utf8.count <= 4096 }) ?? true else {
            throw Problem(.badRequest, "Use absolute paths starting with / for the input files")
        }
    }

    private func check(note: String?) throws {
        guard note?.count ?? 0 <= 10_000 else {
            throw Problem(.badRequest, "A note can have up to 10,000 characters. Name a file with the rest")
        }
    }

    /// The scene or script in the command says more than the name of the program.
    static func name(for command: [String]) -> String {
        func last(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }
        if let scene = CommandLineText.scene(of: command) {
            return String(last(scene).dropLast(6))
        }
        let scripts = [".py", ".sh", ".js", ".rb", ".pl", ".command"]
        let script = command.first { word in scripts.contains { word.lowercased().hasSuffix($0) } }
        return last(script ?? command.first ?? "job")
    }

    /// A plug-in knows its programs.
    private func workload(of command: [String]) -> Workload {
        workshop.plugins.plugin(for: command).map { $0.usesGPU ? .gpu : .cpu } ?? Self.workload(of: command)
    }

    /// Careful by default: a job counts as a GPU job unless it is known not to be one.
    static func workload(of command: [String]) -> Workload {
        let program = command.first?.split(separator: "/").last.map { $0.lowercased() } ?? ""
        if program == "ffmpeg" || program.hasPrefix("ffmpeg-") { return .cpu }
        if BlenderCommand.isBlender(command), let device = command.firstIndex(of: "--cycles-device"),
            device + 1 < command.count, command[device + 1].uppercased() == "CPU"
        {
            return .cpu
        }
        return .gpu
    }

    // MARK: Turns

    private func turn(_ ask: TurnAsk) async throws -> JobReport {
        try check(waitsFor: ask.waitsFor)
        try check(command: ask.command, name: ask.name, note: ask.note, ask.expectedSeconds, ask.memoryBytes)
        if let need = ask.memoryBytes, let most = await engine.mostMemory(), need > most {
            // The script would wait in its terminal for something that can't happen.
            throw Problem(.notPossibleNow, WaitReason.tooBig(needs: need, most: most).sentence())
        }
        let placement = try real(ask.placement ?? .automatic)
        if let other = try await overtaken(by: nil, at: placement, asking: ask.sender) {
            // The script waits in its terminal, so it asks once it has a place.
            throw Problem(
                .needsApproval,
                "That would go ahead of \(other.request.name), which belongs to \(other.request.sender.name). Take a turn "
                    + "without a place first, and then ask for one with bullpen priority")
        }
        try check(inputs: ask.inputs)
        var request = JobRecord.Request(
            name: ask.name ?? Self.name(for: ask.command), command: ask.command, directory: ask.directory,
            environment: [:], sender: ask.sender, workload: ask.workload ?? workload(of: ask.command),
            memoryBytes: ask.memoryBytes, expectedSeconds: ask.expectedSeconds, waitsFor: ask.waitsFor ?? [],
            allowPauses: ask.allowPauses ?? true, isTurn: true)
        (request.inputs, request.note) = (ask.inputs, ask.note)
        let (id, _) = try await engine.turn(request, placement: placement, caller: caller)
        turns.insert(id)
        // It may have left while its turn was put in line.
        if isClosed { await close() }
        return try await report(id)
    }

    /// Only what the job's own program started may use its place. The variable that names the job can end up anywhere.
    private func turn(inside ask: TurnInsideAsk) async throws -> TurnInsideAsk.Answer {
        let needsTurn = TurnInsideAsk.Answer(mayRun: false, needsTurn: true)
        guard let caller, let table = await programs(around: caller, in: ask.job) else { return needsTurn }
        let workload = ask.workload ?? workload(of: ask.command)
        if let process = ask.process {
            let program = table.descendants(of: caller.pid).first { $0.pid == process }?.identity ?? caller
            if workload == .gpu { await engine.stepRuns(of: ask.job, caller: caller, program: program) }
            return .init(mayRun: true)
        }
        // It may have left while this looked.
        if isClosed { return needsTurn }
        let key = UUID()
        steps.insert(key)
        let answer = try await engine.step(
            key, of: ask.job, caller: caller, ancestors: Set(table.ancestors(of: caller.pid)),
            workload: workload)
        switch answer {
        case .mayRun: return .init(mayRun: true)
        case .cancelled: return .init(mayRun: false)
        case .needsOwnTurn: return needsTurn
        }
    }

    /// The programs on this Mac, if a program is the one of a job or was started by it.
    private func programs(around program: ProcessIdentity, in job: JobID) async -> ProcessTable? {
        guard let holder = await engine.holder(of: job), let table = ProcessTable.now(),
            table.isRunning(holder), table.members(of: holder.pid).contains(where: { $0.identity == program })
        else { return nil }
        return table
    }

    /// `nil` for a turn that was cancelled, so its script must not run or go on.
    private func run(of id: JobID) async throws -> TurnRun? {
        if let run = await engine.turnRun(id) { return run }
        let job = try find(id)
        if job.request.isTurn, job.state == .cancelled { return nil }
        throw Problem(.notPossibleNow, "The turn of \(job.request.name) is over")
    }

    /// Only who runs a script can say that it may start, or that it has ended.
    private func mustOwn(_ id: JobID) async throws {
        let job = try find(id)
        // After a restart of the service, the program that asked an earlier one still knows its script.
        let isFromBefore = await engine.isTurnFromBefore(id)
        guard turns.contains(id) || isFromBefore && caller != nil && job.findings.caller == caller else {
            throw Problem(
                .notPossibleNow, "The turn of \(job.request.name) belongs to another terminal, or is over")
        }
    }

    // MARK: Settings and the Mac

    private func settings(_ ask: SettingsAsk) async throws -> SettingsAsk.Answer {
        var keys = Settings.keys
        if let name = ask.name {
            keys = [try Settings.key(name)]
            if let value = ask.value {
                // It makes Bullpen talk to somebody outside of this Mac.
                guard name != "look-for-updates" || value == "off" || ask.sender?.isPerson == true else {
                    throw Problem(
                        .needsApproval,
                        "Only the owner of this Mac decides whether Bullpen checks GitHub for updates. They can turn it on in the app, under Settings"
                    )
                }
                try await engine.set(name, to: value, isOwner: ask.sender?.isPerson == true)
            }
        } else if await !engine.hasBattery() {
            keys.removeAll { $0.name == "battery" }
        }
        let settings = await engine.settings
        return .init(
            settings: keys.map {
                .init(
                    name: $0.name, title: $0.title, value: $0.typed(settings), text: $0.shown(settings),
                    most: $0.name == "gpu-jobs" ? "\(Settings.mostGPUJobs)" : nil)
            })
    }

    private func presets(_ ask: PresetsAsk) throws -> PresetsAsk.Answer {
        if let name = ask.preset?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard 1...100 ~= name.count, !name.contains(where: \.isNewline) else {
                throw Problem(.badRequest, "The name of a preset has 1 to 100 characters, on one line")
            }
            // As people read names, and not only for plain letters.
            let same = try store.presets().map(\.name).filter {
                $0.localizedCaseInsensitiveCompare(name) == .orderedSame
            }
            if let options = ask.options {
                try options.checkPreset()
                try check(note: options.note)
                for old in same { try store.deletePreset(old) }
                try store.save(Preset(name: name, options: options))
            } else {
                guard !same.isEmpty else { throw Problem(.badRequest, "There is no preset \"\(name)\"") }
                for old in same { try store.deletePreset(old) }
            }
        }
        return .init(presets: try store.presets())
    }

    private func plugins(_ ask: PluginsAsk) async throws -> PluginsAsk.Answer {
        let plugins = workshop.plugins
        @Sendable func uses(_ name: String, _ job: JobRecord) -> Bool {
            job.request.plugin.map { PluginStore.isSame($0, name) } ?? false
        }
        func answer(_ one: Plugin?, _ replaced: Plugin? = nil) -> PluginsAsk.Answer {
            .init(
                plugins: plugins.all().map(\.report), plugin: one?.report, replaced: replaced?.report)
        }
        guard ask.add == nil || ask.remove == nil else {
            throw Problem(.badRequest, "Add one plug-in or remove one, not both at once")
        }
        if ask.onlyLooks == true {
            guard let folder = ask.add else { return answer(nil) }
            let (plugin, replaced) = try await plugins.look(at: folder)
            return answer(plugin, replaced)
        }
        if let folder = ask.add {
            guard ask.sender?.isPerson == true else {
                throw Problem(
                    .needsApproval,
                    "A plug-in is a program that runs under the account of the owner of this Mac, so only they can add it: "
                        + "in Settings of the app, or in Terminal with  bullpen plugins add "
                        + CommandLineText.quoted([folder]))
            }
            let running = await engine.withPrograms()
            let (plugin, replaced) = try await plugins.add(
                folder, replacing: ask.replaces == true, expecting: ask.expects
            ) { [store] old in
                // Copying takes a while. A program is on record before it runs, so this also sees one that has started
                // since then.
                let jobs = try store.queue().filter {
                    uses(old.name, $0) && (running.contains($0.id) || $0.findings.program != nil)
                }
                guard let job = jobs.first else { return }
                throw Problem(
                    .notPossibleNow,
                    "\(job.request.name) renders with \(old.name) \(old.version) right now. Pause it first:  "
                        + "bullpen pause \(job.id)")
            }
            let waiting = try store.queue().filter { uses(plugin.name, $0) }
            await engine.lookAgain(at: waiting.map(\.id))
            return answer(plugin, replaced)
        }
        if let name = ask.remove {
            guard ask.sender?.isPerson == true else {
                throw Problem(
                    .needsApproval,
                    "Only the owner of this Mac can remove a plug-in, either in the app under Settings or in Terminal with  "
                        + "bullpen plugins remove \(CommandLineText.quoted([name]))")
            }
            return answer(
                try plugins.remove(name) { name in
                    let jobs = try store.queue().filter { uses(name, $0) }
                    guard !jobs.isEmpty else { return }
                    let list = jobs.map { "\($0.id)" }.joined(separator: ", ")
                    throw Problem(
                        .notPossibleNow,
                        "\(jobs.count == 1 ? "Job \(list) still needs" : "Jobs \(list) still need") \(name). "
                            + "It can go once \(jobs.count == 1 ? "that job has" : "those jobs have") ended")
                })
        }
        return answer(nil)
    }

    /// Whether every word is in its name, sender, folder or command, or is its number.
    private static func has(_ job: JobRecord, _ words: [String]) -> Bool {
        // The command has the name of the scene or script.
        let texts: [String?] = [
            job.request.name, job.request.sender.name, job.request.folder ?? job.findings.folder,
            job.request.command.joined(separator: " "),
        ]
        return words.allSatisfy { word in
            texts.contains { $0?.localizedStandardContains(word) == true } || word == "\(job.id)"
        }
    }

    private func history(_ ask: HistoryAsk) async throws -> HistoryAsk.Answer {
        let text = ask.text ?? ""
        guard text.count <= 200 else { throw Problem(.badRequest, "Search for up to 200 characters") }
        let ended: [JobReport.State] = [.finished, .failed, .cancelled]
        guard ask.state.map(ended.contains) ?? true else {
            throw Problem(.badRequest, "Jobs in the history are finished, failed or cancelled")
        }
        let limit = ask.limit ?? 100
        guard 1...1000 ~= limit else { throw Problem(.badRequest, "Ask for 1 to 1,000 jobs") }
        // Before the jobs are read, so that a change in between is found the next time.
        let version = store.historyVersion
        if ask.since == version { return .init(version: version, jobs: nil, count: 0, submitters: []) }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let all = try store.history()
        let fitting = all.filter { job in
            (ask.state.map { $0.rawValue == job.state.rawValue } ?? true)
                && (ask.submittedBy.map { $0 == job.request.sender.name } ?? true) && Self.has(job, words)
        }
        let reports = try await reports(fitting.prefix(limit))
        let submitters = Dictionary(grouping: all, by: \.request.sender.name).mapValues(\.count)
        return .init(
            version: version, jobs: reports, count: fitting.count,
            submitters: submitters.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key))
    }

    private func remove(_ ask: RemoveAsk) throws -> RemoveAsk.Answer {
        guard ask.sender.isPerson == true else {
            throw Problem(.needsApproval, "Only the owner of this Mac can remove jobs from the history")
        }
        let jobs: [JobRecord]
        switch (ask.job, ask.before) {
        case (let id?, nil):
            let job = try find(id)
            guard job.state.hasEnded else {
                throw Problem(
                    .notPossibleNow,
                    "\(job.request.name) hasn't ended. Cancel it first, or wait until it is done")
            }
            jobs = job.findings.isRemoved == true ? [] : [job]
        case (nil, let day?): jobs = try store.history().filter { ($0.endedAt ?? .distantPast) < day }
        default: throw Problem(.badRequest, "Name a job, or a day before which the jobs ended")
        }
        return .init(
            jobs: ask.onlyCounts == true ? jobs.count : try store.removeFromLists(jobs.map(\.id)))
    }

    private static let mostFound = 30

    private func find(_ text: String) async throws -> FindAsk.Answer {
        guard text.count <= 200 else { throw Problem(.badRequest, "Search for up to 200 characters") }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return .init(jobs: [], frames: []) }
        let all = Array(try store.everyJob().filter { $0.findings.isRemoved != true }.reversed())
        let jobs = all.filter { Self.has($0, words) }
        var frames: [FindAsk.Frame] = []
        var hasMore = jobs.count > Self.mostFound
        if let number = words.last.flatMap({ Int($0) }) {
            let names = Array(words.dropLast())
            for job in all where names.isEmpty || Self.has(job, names) {
                guard let frame = try store.finished(FrameSet([number]), of: job.id, limit: 1).first else {
                    continue
                }
                guard frames.count < Self.mostFound else {
                    hasMore = true
                    break
                }
                frames.append(
                    .init(
                        job: job.id, name: job.request.name,
                        frame: Engine.shown(frame, in: job.findings.folder ?? job.request.folder)))
            }
        }
        let plan = try await engine.finishPlan()
        let reports = try await reports(jobs.prefix(Self.mostFound), plan: plan)
        return .init(jobs: reports, frames: frames, isCut: hasMore ? true : nil)
    }

    /// Resets that hit no job stand in no log, so they are added here.
    private func issues() throws -> IssuesAsk.Answer {
        let days = 7
        let since = Date().addingTimeInterval(-Double(days) * 86400)
        var names: [JobID: String] = [:]
        let known = try store.issues(since: since, limit: Self.mostIssues)
        for job in Set(known.map(\.job)) { names[job] = try store.job(job)?.request.name }
        let inLogs = known.map { event, job in
            IssuesAsk.Issue(
                at: event.at, kind: event.kind.rawValue, text: event.text, job: job, name: names[job])
        }
        let resets = try store.gpuResets().filter { reset in
            reset >= since
                && !known.contains { event, _ in
                    event.kind == .gpuReset && abs(event.at.timeIntervalSince(reset)) < 60
                }
        }
        let others = resets.map {
            IssuesAsk.Issue(
                at: $0, kind: JobEvent.Kind.gpuReset.rawValue, text: "The GPU was reset")
        }
        return .init(
            issues: (inLogs + others).sorted { $0.at > $1.at }, days: days)
    }
    private static let mostIssues = 50

    private func mac(_ ask: MacAsk) async throws -> MacReport {
        guard var report = await station.report() else {
            throw Problem(.internalError, "macOS didn't answer")
        }
        if ask.programs == true { report.programs = await station.programs(owned: await engine.programs()) }
        if ask.history == true { report.history = await station.recent() }
        // Without a queue, nobody has looked for a while.
        await engine.decide()
        let (rendering, hold) = await engine.usingTheGPU()
        report.rendering = rendering
        report.hold = hold
        report.gpuResetAt = await engine.gpuResetAt
        return report
    }
}

extension Plugin {
    var report: PluginReport {
        let path = folder.path(percentEncoded: false)
        return PluginReport(
            name: name, version: version, programs: programs, gpu: usesGPU,
            folder: path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path)
    }
}
