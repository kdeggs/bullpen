import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import Foundation
import Synchronization

/// Takes one job from its first frame to its last.
///
/// It keeps the render program open between frames, so a pause costs nothing while there is memory for it. Everything
/// that matters is on disk before the next step, so `run` can start over after a crash at any point.
public actor JobRun {
    public enum Outcome: Hashable, Sendable {
        /// Stopped between two frames because it was asked to. The program may still be open.
        case paused
        case needsApproval
        case finished
        /// The frames that somebody chose are rendered again, and the job is what it was before.
        case asBefore
        case failed(String)
        /// Can't go on until something outside the job changes, such as a drive that is missing. Worth trying again.
        case blocked(String)
        /// Can't go on until someone decides, because a file that isn't the job's is in the way.
        case inTheWay(String)
        /// Someone stopped it in the middle.
        case interrupted
    }

    public struct Rules: Sendable {
        /// How often a frame is tried again.
        public var retries = 3
        /// Gives a program that crashed time to let go of its memory.
        public var pauseBeforeRetry: Duration = .seconds(10)
        /// After this many frames in a row that failed on every retry, the rest won't work either.
        public var hopeless = 3
        /// How long macOS may take to open the output folder. It waits without end for someone to answer a prompt.
        public var folderPatience: Duration = .seconds(5)
        /// A frame that fails with less free space than this failed because the drive is full.
        public var tooLittleSpace: Int64 = 100_000_000
        /// How long reading, checking or moving the files of a frame may take before the drive counts as stuck.
        public var drivePatience: Duration = .seconds(120)

        public init() {}
    }

    /// The frame that is rendering now.
    public struct Current: Hashable, Sendable {
        public var frame: Int
        public var began: Date
        public var samplesDone: Int?
        public var samples: Int?
    }

    public let id: JobID
    private let now = Mutex<Current?>(nil)
    public nonisolated var current: Current? { now.withLock { $0 } }
    private let retrying = Mutex(false)
    public nonisolated var isRetrying: Bool { retrying.withLock { $0 } }

    private let store: Store
    private let worker: any FrameWorker
    private let rules: Rules
    private let clock: @Sendable () -> Date
    private let startOfMac: Date?
    private var willRun: ChildProcess.WillRun = { _ in }
    private var isOpen = false
    private var isInterrupted = false
    private var rest = Rest()
    private var shouldPause: @Sendable () async -> Bool = { false }
    private let wait = DriveWork.Wait()
    private var canReadScene = true
    /// Frames that are rendered, and whose files can't get into their place because others are there. They wait in the
    /// staging folder until somebody decides, and the job goes on with the rest.
    private var waiting: [Int: Obstacle] = [:]
    private var hasLookedAround = false
    private struct Obstacle: Equatable {
        /// What is in the way, and how it was.
        var files: [String]
        var stamp: String?
    }

    /// - Parameter startOfMac: When the Mac started. Without it, frames that were finished while no service was running
    ///   are rendered again.
    public init(
        _ id: JobID, store: Store, worker: any FrameWorker, rules: Rules = Rules(),
        startOfMac: Date? = ProcessTable.startOfMac(), clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = id
        self.store = store
        self.worker = worker
        self.rules = rules
        self.startOfMac = startOfMac
        self.clock = clock
    }

    /// Renders until the job ends, needs someone, or `shouldPause` says so between two frames.
    public func run(
        willRun: @escaping ChildProcess.WillRun = { _ in },
        shouldPause: @escaping @Sendable () async -> Bool
    ) async -> Outcome {
        self.willRun = willRun
        self.shouldPause = shouldPause
        var outcome: Outcome
        do {
            outcome = try await render()
        } catch let stop as Stop {
            outcome = stop.outcome
        } catch let problem as PlacementProblem {
            outcome = .blocked(problem.description)
        } catch {
            outcome = .blocked(Self.noRecord(error))
        }
        // Whatever else went wrong at the same time came from stopping it.
        if isInterrupted, outcome != .finished { outcome = .interrupted }
        if outcome != .paused { await close() }
        return outcome
    }

    static func noRecord(_ error: any Error) -> String {
        "Bullpen can't keep its own record of this job: \(error)"
    }

    public func close() async {
        isOpen = false
        await worker.close()
    }

    public func interrupt() async {
        isInterrupted = true
        rest.cutShort()
        wait.cutShort()
        await worker.interrupt()
    }

    public var isLoaded: Bool { get async { await worker.program != nil } }

    private struct Stop: Error { let outcome: Outcome }

    private func goOn() throws {
        if isInterrupted { throw Stop(outcome: .interrupted) }
    }

    private func note(_ kind: JobEvent.Kind, _ text: String) { store.note(kind, text, for: id, at: clock()) }

    // MARK: Files

    /// Does something with the files in a folder, and gives up when the drive doesn't answer.
    private func onDrive<Value: Sendable>(
        _ folder: URL, _ work: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try goOn()
        let result = await DriveWork.shared.run(in: folder, patience: rules.drivePatience, wait: wait, work)
        guard let result else {
            try goOn()
            throw Stop(outcome: .blocked("The drive with \(folder.lastPathComponent) doesn't answer"))
        }
        return try result.get()
    }

    // MARK: The loop

    private func render() async throws -> Outcome {
        guard var job = try store.job(id) else { return .failed("The job is gone") }
        var ready: String?
        // A missing drive is noticed before the scene loads for nothing.
        if let folder = job.request.folder ?? job.findings.folder {
            try await prepare(folder)
            ready = folder
        }
        while true {
            try goOn()
            guard let frames = job.frames, let folder = job.request.folder ?? job.findings.folder else {
                guard !isOpen else {
                    let missing =
                        job.frames == nil
                        ? "which frames to render. Give the job a range"
                        : "where the frames go. Give the job an output folder"
                    return .failed("Bullpen doesn't know \(missing)")
                }
                job = try await open()
                continue
            }
            if folder != ready {
                try await prepare(folder)
                ready = folder
            }
            if let new = job.findings.again?.new {
                // One that began before somebody asked isn't the answer, and may wait for its place by now.
                let early = waiting.keys.filter(new.contains)
                for frame in early {
                    try giveUp(frame)
                    waiting[frame] = nil
                }
                job =
                    try store.change(id) {
                        $0.findings.again?.new = nil
                        $0.findings.noLongerInTheWay(FrameSet(early))
                    } ?? job
                // Somebody may have repaired the scene first, and the program still has the old one in memory.
                if isOpen, await hasSceneChanged(since: job) {
                    await worker.close()
                    isOpen = false
                }
            }
            try await lookAround(folder, for: frames, job)
            let known = try store.frames(of: id)
            func have(_ state: FrameRecord.State) -> FrameSet {
                FrameSet(known.filter { $0.state == state }.map(\.frame))
            }
            let again = job.findings.again
            let waits = FrameSet(waiting.keys)
            let left = (again?.frames ?? FrameSet()).subtracting(waits)
            var next = job.order(of: frames).next(
                done: have(.done).subtracting(left).union(waits), setAside: have(.failed).subtracting(left),
                isApproved: job.isApproved)
            // Everything else is done, or somebody wants to see these before the rest.
            let isDue =
                switch next {
                case .render: again?.before != nil && left.isEmpty
                case .needsApproval: !waits.intersection(job.request.testFrames ?? FrameSet()).isEmpty
                case .ended: true
                }
            if isDue, left.isEmpty, !waits.isEmpty {
                // Somebody may have moved the files meanwhile, or allowed to replace them.
                try await placeWaiting(FramePlacer(output: Self.folder(folder)))
                guard FrameSet(waiting.keys) == waits else {
                    job = try store.job(id) ?? job
                    continue
                }
                return .inTheWay(question())
            }
            if again?.before != nil {
                if let frame = left.first {
                    next = .render(frame)
                } else if let failed = again?.failed {
                    return .failed(Self.sentence(again: failed, there: have(.done)))
                } else if case .ended = next {
                } else {
                    // It had ended before all of its frames were there, and nobody asked for the others.
                    let failed = have(.failed)
                    if again?.before?.state == .failed, let before = again?.failedBefore, before != failed {
                        let missing = frames.subtracting(have(.done)).count
                        let reason =
                            failed.isEmpty
                            ? "\(Words.count(missing, "frame")) of this job \(missing == 1 ? "isn't" : "aren't") rendered yet"
                            : Self.sentence(again: failed, there: FrameSet())
                        try store.change(id) {
                            $0.findings.again?.before = .init(state: .failed, reason: reason)
                        }
                    }
                    return .asBefore
                }
            }
            // Chosen frames may lie outside the range, such as when the scene has become shorter.
            if case .render = next {} else if let frame = left.first { next = .render(frame) }
            switch next {
            case .needsApproval:
                // Without one that somebody could look at, or if approving would end the job at once, there is nothing to
                // decide.
                let isNoneThere = have(.done).intersection(job.request.testFrames ?? FrameSet()).isEmpty
                let failed = Self.failedInARow(known)
                guard isNoneThere || failed >= rules.hopeless else { return .needsApproval }
                let last = known.filter { $0.state == .failed }.max { $0.at < $1.at }?.reason
                let what = isNoneThere ? "All test frames failed" : "The last \(failed) frames all failed"
                return .failed("\(what). \(last ?? "The log says why")")
            case .ended(let setAside):
                if !setAside.isEmpty {
                    return .failed(
                        Self.sentence(
                            setAside.union(again?.failed ?? FrameSet()), isAll: have(.done).isEmpty))
                }
                return again?.failed.map { .failed(Self.sentence(again: $0, there: have(.done))) }
                    ?? .finished
            case .render(let frame):
                let isAgain = left.contains(frame)
                let failed = isAgain ? again?.inARow ?? 0 : Self.failedInARow(known)
                if failed >= rules.hopeless {
                    let last =
                        isAgain
                        ? again?.reason : known.filter { $0.state == .failed }.max { $0.at < $1.at }?.reason
                    return .failed("The last \(failed) frames all failed. \(last ?? "The log says why")")
                }
                guard isOpen else {
                    // The scene may have changed since it was open last, so look at everything again.
                    job = try await open()
                    continue
                }
                if await shouldPause() { return .paused }
                try await render(frame, with: FramePlacer(output: Self.folder(folder)))
                // Someone may have approved or changed the job meanwhile.
                job = try store.job(id) ?? job
            }
        }
    }

    /// On record, so it also counts across pauses.
    private static func failedInARow(_ frames: [FrameRecord]) -> Int {
        frames.sorted { $0.at < $1.at }.reversed().prefix { $0.state == .failed }.count
    }

    private static func folder(_ path: String) -> URL { URL(filePath: path, directoryHint: .isDirectory) }

    /// - Parameter isAll: Whether no other frame is there.
    private static func sentence(_ setAside: FrameSet, isAll: Bool) -> String {
        if isAll {
            return setAside.count == 1
                ? "Frame \(setAside) failed" : "All \(setAside.count) frames failed"
        }
        return setAside.count == 1
            ? "Frame \(setAside) failed, but all the others finished"
            : "Frames \(setAside) failed, but all the others finished"
    }

    /// - Parameter there: Frames that have an earlier version, which one that failed before doesn't.
    private static func sentence(again failed: FrameSet, there: FrameSet) -> String {
        let isOne = failed.count == 1
        let stays =
            failed.subtracting(there).isEmpty
            ? isOne ? ". The previous version is kept" : ". The previous versions are kept" : ""
        return "\(isOne ? "Frame" : "Frames") \(failed) failed\(stays)"
    }

    // MARK: Before the first frame

    /// Whether the files of the scene are others than the ones in memory. If that can't be read, they may be.
    private func hasSceneChanged(since job: JobRecord) async -> Bool {
        guard let files = job.findings.scene?.files, !files.isEmpty else { return false }
        let now = await version(of: files.map { URL(filePath: $0) })?.id
        return now == nil || now != job.findings.version
    }

    private func open() async throws -> JobRecord {
        let before = min(try store.job(id)?.findings.failedStarts ?? 0, rules.retries)
        for attempt in before... {
            if attempt > before { try await waitForRetry() }
            try goOn()
            let began = clock()
            do {
                let facts = try await worker.open(willRun: willRun)
                isOpen = true
                // The program has the scene in memory now, so this is the version it renders from here on.
                let files = facts.files.map { URL(filePath: $0) }
                let loading = clock().timeIntervalSince(began)
                let before = try store.job(id)?.findings.version
                let version = await version(of: files)
                try goOn()
                if let program = facts.program {
                    note(.loaded, "\(program) is ready after \(Words.clock(loading))")
                }
                if let before, let now = version?.id, now != before {
                    note(.changed, "The scene has changed since it was loaded last")
                }
                let known = try store.job(id)?.findings.scene?.warnings ?? []
                for warning in facts.warnings where !known.contains(warning) { note(.changed, warning) }
                let job = try store.change(id) {
                    $0.findings.failedStarts = nil
                    let isOnlyAgain = $0.rendersOnlyAgain
                    // The chosen frames go back to where the others are, which are still the frames of this job.
                    let frames = isOnlyAgain ? $0.findings.scene?.frames : nil
                    $0.findings.scene = facts
                    if let frames { $0.findings.scene?.frames = frames }
                    $0.findings.version = version?.id
                    if let scene = version?.id, let look = facts.look {
                        $0.findings.looks = ($0.findings.looks ?? [:]).merging([scene: look]) { $1 }
                    }
                    $0.findings.sceneSavedAt = version?.savedAt
                    $0.findings.uncheckedFiles = version?.unchecked
                    $0.findings.loadingSeconds = loading
                    let folder = $0.request.folder ?? (isOnlyAgain ? $0.findings.folder : nil) ?? facts.folder
                    // The scene may save somewhere else now, and that can be on another drive.
                    if folder != $0.findings.folder {
                        $0.findings.volume = nil
                        if let last = $0.findings.folder {
                            $0.findings.earlierFolders = ($0.findings.earlierFolders ?? []) + [last]
                        }
                    }
                    $0.findings.folder = folder
                }
                guard let job else { throw Stop(outcome: .failed("The job is gone")) }
                return job
            } catch FrameFailure.impossible(let message) {
                throw Stop(outcome: .failed(message))
            } catch let failure as ChildProcess.LaunchFailure {
                throw Self.stop(for: failure)
            } catch let failure as FrameFailure {
                try goOn()
                // On record, so it also counts across pauses and restarts.
                try store.change(id) { $0.findings.failedStarts = attempt + 1 }
                guard attempt < rules.retries else { throw Stop(outcome: .failed(failure.sentence)) }
                note(.retry, "\(failure.sentence). Retry \(attempt + 1) of \(rules.retries)")
            }
        }
        fatalError("The loop above only ends by returning or throwing")
    }

    /// Without an answer in time, nobody can say which version it is. The render still works, so it isn't asked again.
    private func version(of files: [URL]) async -> (id: String?, savedAt: Date?, unchecked: [String])? {
        guard let scene = files.first else { return nil }
        guard canReadScene else { return (nil, nil, files.map { $0.path(percentEncoded: false) }) }
        // Apart from the frames, which may go into the same folder.
        let place = "Scene \(scene.standardized.path(percentEncoded: false))"
        let result = await DriveWork.shared.run(in: place, patience: rules.drivePatience, wait: wait) { _ in
            (SceneVersion.of(files: files), Self.savedAt(scene))
        }
        canReadScene = result != nil
        guard let (version, savedAt) = try? result?.get() else {
            return (nil, nil, files.map { $0.path(percentEncoded: false) })
        }
        return (version.id, savedAt, version.unreadable.map(\.path))
    }

    /// When a file was saved, for noticing that it changed. May wait for a drive.
    static func savedAt(_ file: URL) -> Date? {
        var info = stat()
        guard stat(file.path(percentEncoded: false), &info) == 0 else { return nil }
        return Date(
            timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }

    private static func stop(for failure: ChildProcess.LaunchFailure) -> Stop {
        Stop(outcome: failure.mayPass ? .blocked(failure.sentence) : .failed(failure.sentence))
    }

    /// Makes sure that frames can be saved in the folder, and finishes what a crash interrupted there.
    private func prepare(_ path: String) async throws {
        let folder = Self.folder(path)
        let expected = try store.job(id)?.findings
        let found = try await check(folder, on: expected?.folder == path ? expected?.volume : nil)
        let warnings = Self.warnings(about: found)
        try store.change(id) {
            $0.findings.folder = path
            $0.findings.volume = found.volume
            $0.findings.warnings = warnings.isEmpty ? nil : warnings
        }
        try await pickUp(FramePlacer(output: folder))
    }

    /// macOS may be asking someone whether Bullpen can open the folder. That can take all night, so this gives up.
    private func check(_ folder: URL, on volume: OutputFolder.Volume? = nil) async throws -> OutputFolder {
        switch await FolderChecks.shared.check(folder, on: volume, patience: rules.folderPatience) {
        case nil: throw Self.noAccess(folder.path(percentEncoded: false))
        case .failure(let problem): throw Stop(outcome: .blocked(problem.description))
        case .success(let found): return found
        }
    }

    static func warnings(about folder: OutputFolder) -> [String] {
        var warnings: [String] = []
        if folder.isTemporary {
            warnings.append("The output folder is temporary, so macOS may delete the frames")
        }
        if let service = folder.syncedBy {
            warnings.append("\(service) syncs the output folder. That can slow down the render")
        }
        return warnings
    }

    private static func noAccess(_ folder: String) -> Stop {
        Stop(outcome: .blocked("Waiting for macOS to allow access to \(folder)"))
    }

    // MARK: After a crash

    /// Another queue may use the same output folder, and has a job with this number too.
    static func stagingName(_ store: Store, _ id: JobID, _ frame: Int) -> String {
        "\(store.id)-job\(id)-\(frame)"
    }
    private func stagingName(_ frame: Int) -> String { Self.stagingName(store, id, frame) }

    /// The job and frame a staging folder is for.
    private static func owner(of staging: String, in store: Store) -> (job: JobID, frame: Int)? {
        guard let match = staging.wholeMatch(of: /([0-9a-f]+)-job(\d+)-(-?\d+)/), match.1 == store.id,
            let job = Int(match.2), let frame = Int(match.3)
        else { return nil }
        return (JobID(job), frame)
    }

    /// What the folder says about a frame that is on record.
    private enum Found {
        case inPlace, staged, missing
    }

    /// Finishes what a crash interrupted, and compares the record with the files.
    private func pickUp(_ placer: FramePlacer) async throws {
        try await stillWaiting(placer)
        let (id, store, startOfMac, now) = (id, store, startOfMac, clock())
        let waits = Set(waiting.keys)
        let records = try store.frames(of: id).filter { $0.state != .failed && !waits.contains($0.frame) }
        let known = Set(try store.frames(of: id).map(\.frame))
        let settled = Set(try store.frames(of: id).filter { $0.state != .placing }.map(\.frame))
        let again = try store.job(id)?.findings.again
        let names = Dictionary(uniqueKeysWithValues: records.map { ($0.frame, stagingName($0.frame)) })
        let alone: [Int]
        let found: [(FrameRecord, Found)]
        let stays: Set<Int>
        do {
            (alone, found, stays) = try await onDrive(placer.output) {
                // The check cleans up after itself, so the folder may not exist yet.
                try FileManager.default.createDirectory(at: placer.output, withIntermediateDirectories: true)
                let folder = try placer.folderNumber()
                // A program that outlives the service still finishes its frame, and nobody was there to place it.
                let finished = try startOfMac.map { try placer.finished(since: $0) } ?? []
                let alone = try finished.compactMap { name -> Int? in
                    guard let owner = Self.owner(of: name, in: store), owner.job == id else { return nil }
                    if !known.contains(owner.frame) { return owner.frame }
                    // A new version of a frame that is there. One from before somebody asked for it isn't the new one.
                    guard settled.contains(owner.frame), again?.frames.contains(owner.frame) == true,
                        let askedAt = again?.askedAt
                    else { return nil }
                    return try placer.wasSaved(name, since: max(askedAt, startOfMac!)) ? owner.frame : nil
                }
                let placing = Set(records.filter { $0.state == .placing }.map(\.frame)).union(alone).union(
                    waits)
                var kept: [JobID: Set<Int>] = [:]
                _ = try placer.recover { name in
                    guard let owner = Self.owner(of: name, in: store) else { return false }
                    if owner.job == id { return !placing.contains(owner.frame) }
                    // Another job may be rendering into the same folder right now.
                    guard let other = try store.job(owner.job) else { return true }
                    guard other.state.hasEnded else { return false }
                    // Rendered and read, and never in its place. Somebody may still resume that job.
                    if kept[owner.job] == nil {
                        kept[owner.job] = Set(
                            try store.frames(of: owner.job).filter {
                                $0.state == .placing && $0.digest != nil
                            }
                            .map(\.frame))
                    }
                    let isLongAgo = other.endedAt.map { now.timeIntervalSince($0) > Looks.isOld } ?? true
                    return isLongAgo || !kept[owner.job]!.contains(owner.frame)
                }
                let found = try records.map { record in
                    (
                        record,
                        try Self.look(for: record, stagedAs: names[record.frame]!, placer, since: startOfMac)
                    )
                }
                // A drive that went away meanwhile looks as if every frame were gone.
                guard try placer.folderNumber() == folder else {
                    throw PlacementProblem.system(file: placer.output.lastPathComponent, code: ENODEV)
                }
                let stays = (again?.earlier ?? [:]).filter { (try? placer.arePlaced($0.value.files)) == true }
                try Self.settle(id, in: store, placer)
                return (alone, found, Set(stays.keys))
            }
        } catch let stop as Stop {
            throw stop
        } catch let problem as PlacementProblem {
            throw Stop(outcome: .blocked(problem.description))
        } catch let problem as CocoaError {
            throw Stop(outcome: .blocked(problem.localizedDescription))
        }
        guard let job = try store.job(id) else { throw Stop(outcome: .failed("The job is gone")) }
        for (record, place) in found {
            switch place {
            case .inPlace where record.state == .placing:
                var done = record
                done.state = .done
                try isOver(record.frame)
                try store.record(done)
            case .inPlace: break
            // Left over from before the job had ended. Nobody chose this one, so it must not hold up the others.
            case .staged where job.rendersOnlyAgain && again?.frames.contains(record.frame) != true:
                try stayAsBefore(record.frame)
            case .staged: try await placeAgain(record, with: placer, job: job)
            // Somebody took it away after the job had ended, and didn't ask for a new one.
            case .missing
            where record.state == .done && job.rendersOnlyAgain
                && again?.frames.contains(record.frame) != true:
                break
            case .missing:
                if !stays.contains(record.frame) {
                    try store.change(id) { $0.findings.again?.earlier?[record.frame] = nil }
                }
                try giveUp(record.frame)
            }
        }
        for frame in alone where !job.rendersOnlyAgain || again?.frames.contains(frame) == true {
            let record = FrameRecord(
                job: id, frame: frame, state: .placing, files: [], attempts: 1, scene: job.findings.version,
                at: clock())
            try await placeAgain(record, with: placer, job: job)
        }
        // Some may have to render again, such as when somebody has deleted what was waiting. Others wait on, although
        // nobody asked for them this time.
        let placing = FrameSet(try store.frames(of: id).filter { $0.state == .placing }.map(\.frame))
        try store.change(id) {
            let left = ($0.findings.inTheWay ?? FrameSet()).union(FrameSet(waiting.keys)).intersection(
                placing)
            $0.findings.inTheWay = left.isEmpty ? nil : left
        }
    }

    /// Writes down which new versions of a cancelled job got into their place after all, and what they replaced. The moves
    /// themselves are finished before. May wait for a drive.
    static func settle(_ id: JobID, in store: Store, _ placer: FramePlacer) throws {
        // The others may still be on their way, such as past a file that is locked.
        let arrived = (try store.job(id)?.findings.unfinished ?? [:]).values.filter {
            (try? FrameDigest.of($0.files, in: placer.output)) == $0.digest
        }
        guard !arrived.isEmpty else { return }
        let (kept, known) = (try ReplacedFrames.all(in: placer.output), try store.replaced())
        for new in arrived {
            guard let old = try store.finished(FrameSet([new.frame]), of: id, limit: 1).first,
                let digest = old.digest
            else { continue }
            let name = stagingName(store, id, new.frame)
            for one in kept where one.id == name && !known.contains(where: { $0.isAbout(one) }) {
                let folder = ReplacedFrames.folder(of: one, in: placer.output)
                guard (try? FrameDigest.of(one.files, in: folder)) == digest else { continue }
                try store.record(
                    .init(
                        job: id, frame: new.frame, at: one.date, digest: digest, bytes: one.byteCount,
                        name: name, scene: old.scene))
            }
        }
        let records = arrived.map { one in
            var new = one
            (new.state, new.isAgain) = (.done, true)
            return new
        }
        try store.change(id, with: records) { job in
            for new in records { job.findings.unfinished?[new.frame] = nil }
        }
    }

    private static func look(
        for record: FrameRecord, stagedAs name: String, _ placer: FramePlacer, since startOfMac: Date?
    ) throws -> Found {
        // It was read in full before. Now it only has to be there.
        if record.state == .done { return try placer.arePlaced(record.files) ? .inPlace : .missing }
        guard let digest = record.digest else {
            // It was rendered, and nobody could read it yet.
            guard let startOfMac else { return .missing }
            return try placer.wasSaved(name, since: startOfMac) ? .staged : .missing
        }
        // The crash came around the move. The name alone doesn't say whose file is there now.
        if try matches(
            digest, { () throws(FrameProblem) in try FrameDigest.of(record.files, in: placer.output) })
        {
            return .inPlace
        }
        return (try? placer.digest(name)) == digest ? .staged : .missing
    }

    /// A file that is missing or being written is another one. A file that can't be read may be the one.
    private static func matches(_ digest: String, _ read: () throws(FrameProblem) -> String) throws -> Bool {
        do throws(FrameProblem) {
            return try read() == digest
        } catch {
            if case .unreadable = error.kind { throw PlacementProblem.notWhole(error) }
            return false
        }
    }

    /// Places a frame that was rendered before. If it isn't usable after all, it renders again.
    private func placeAgain(_ record: FrameRecord, with placer: FramePlacer, job: JobRecord) async throws {
        do {
            try await place(record, with: placer, job: job)
        } catch is FrameFailure {
            // It renders again, and the record says already what is there instead.
        }
    }

    // MARK: One frame

    /// Waits a moment before something is tried again. If the job should pause, such as after a GPU reset, it does so
    /// here. Otherwise one reset could use up every retry.
    private func waitForRetry() async throws {
        await rest.begin(rules.pauseBeforeRetry).value
        try goOn()
        if await asksToPause() { throw Stop(outcome: .paused) }
    }
    /// Before something is tried again. It doesn't count as another frame.
    private func asksToPause() async -> Bool {
        retrying.withLock { $0 = true }
        defer { retrying.withLock { $0 = false } }
        return await shouldPause()
    }

    /// Afterwards the frame is in place, or set aside.
    private func render(_ frame: Int, with placer: FramePlacer) async throws {
        let name = stagingName(frame)
        defer { now.withLock { $0 = nil } }
        var reason: String?
        let before = min(try store.job(id)?.findings.failedTries?[frame] ?? 0, rules.retries)
        for attempt in (before + 1)...(rules.retries + 1) {
            if attempt > before + 1 {
                // A render that made room for this one, such as for a trial frame, doesn't stand still while it waits.
                if await asksToPause() { throw Stop(outcome: .paused) }
                try await waitForRetry()
            }
            try goOn()
            if !isOpen { _ = try await open() }
            let began = clock()
            now.withLock { $0 = Current(frame: frame, began: began) }
            do {
                let staging = try await onDrive(placer.output) {
                    try placer.clearStagingFolder(for: name)
                    return try placer.makeStagingFolder(for: name)
                }
                try await worker.render(frame, into: staging.path(percentEncoded: false)) {
                    [weak self] done, total in
                    self?.report(frame, done, total)
                }
                guard let job = try store.job(id) else { throw Stop(outcome: .failed("The job is gone")) }
                let record = FrameRecord(
                    job: id, frame: frame, state: .placing, files: [],
                    seconds: clock().timeIntervalSince(began), attempts: attempt, scene: job.findings.version,
                    at: clock())
                try await place(record, with: placer, job: job)
                if before > 0 || attempt > 1 { try forgetTries(of: frame) }
                return
            } catch let failure as FrameFailure {
                if case .failed = failure {} else { isOpen = false }
                reason = failure.sentence
                if !isInterrupted {
                    let next =
                        attempt <= rules.retries
                        ? "Retry \(attempt) of \(rules.retries)"
                        : "No retries left, so Bullpen skips this frame"
                    note(
                        attempt <= rules.retries ? .retry : .setAside,
                        "Frame \(frame) failed: \(failure.sentence). \(next)")
                }
            } catch let failure as ChildProcess.LaunchFailure {
                throw Self.stop(for: failure)
            } catch let problem as PlacementProblem {
                throw Stop(outcome: .blocked(problem.description))
            }
            try await cleanUp(name, in: placer)
            // On record, so it also counts across pauses, trials and restarts. Not if somebody stopped the frame or the
            // drive was the reason, because then `cleanUp` ends the run.
            try store.change(id) { $0.findings.failedTries = [frame: attempt] }
        }
        if try !store.finished(FrameSet([frame]), of: id, limit: 1).isEmpty {
            note(.setAside, "The previous version of frame \(frame) is kept")
        } else {
            try store.record(
                FrameRecord(
                    job: id, frame: frame, state: .failed, files: [], attempts: rules.retries + 1,
                    scene: try store.job(id)?.findings.version, reason: reason, at: clock()))
        }
        try isOver(frame, failed: reason ?? "")
        try forgetTries(of: frame)
    }

    private func forgetTries(of frame: Int) throws {
        try store.change(id) { $0.findings.failedTries?[frame] = nil }
    }

    /// Clears a failed try away, and finds out whether the drive was the reason.
    private func cleanUp(_ name: String, in placer: FramePlacer) async throws {
        try goOn()
        // Looked at first, because a half-saved frame may be what fills the drive.
        let answer = await FolderChecks.shared.check(placer.output, patience: rules.folderPatience)
        guard let answer else { throw Self.noAccess(placer.output.path(percentEncoded: false)) }
        do {
            try await onDrive(placer.output) { try placer.clearStagingFolder(for: name) }
        } catch let stop as Stop {
            throw stop
        } catch {
            // What the check found matters more.
        }
        switch answer {
        case .failure(let problem): throw Stop(outcome: .blocked(problem.description))
        case .success(let found) where found.freeBytes < rules.tooLittleSpace:
            let problem = FolderProblem(folder: placer.output.lastPathComponent, kind: .full)
            throw Stop(outcome: .blocked(problem.description))
        case .success: break
        }
    }

    /// Checks a staged frame, moves it into the output folder and records it.
    ///
    /// Throws a `FrameFailure` if what is staged isn't a frame. After anything else, the frame stays on record as
    /// `placing`, so it is placed later instead of rendered again.
    private func place(_ frame: FrameRecord, with placer: FramePlacer, job: JobRecord) async throws {
        let name = stagingName(frame.frame)
        var record = frame
        // Until the new version is in place, everything can still go back to how it was.
        if let earlier = try store.finished(FrameSet([frame.frame]), of: id, limit: 1).first {
            try store.change(id) {
                var again = $0.findings.again ?? JobRecord.Again()
                again.earlier = (again.earlier ?? [:]).merging([frame.frame: earlier]) { $1 }
                $0.findings.again = again
            }
        }
        // The program is done with it. If the drive doesn't answer from here on, it is still known to be rendered.
        try store.record(record)
        do {
            (record.files, record.digest, record.stamp) = try await onDrive(placer.output) {
                (try placer.staged(name), try placer.digest(name), try placer.stamp(name))
            }
        } catch let stop as Stop {
            try stayAsBefore(frame.frame)
            throw stop
        } catch let problem as PlacementProblem {
            if case .system = problem { throw problem }
            try giveUp(frame.frame)
            throw FrameFailure.failed(problem.description)
        }
        guard !record.files.isEmpty else {
            try giveUp(frame.frame)
            throw FrameFailure.failed("The render program saved no file for frame \(frame.frame)")
        }
        // From here on a crash can leave the file in place without a record that it is done.
        try store.record(record)
        let size = job.findings.scene?.size
        do { try goOn() } catch {
            try stayAsBefore(frame.frame)
            throw error
        }
        do {
            let (expected, now) = (size, clock())
            // Only its own version makes room. After a failed frame, a file of that name is from somebody else.
            let earlier = try store.job(id)?.findings.again?.earlier?[record.frame]
            record.isAgain = earlier != nil
            let replaces = job.request.replaces || record.isAgain
            // What this one replaces, so that somebody can let go of it later.
            // Another job may have rendered it since this one did.
            let candidates = [earlier, replaces ? try store.owner(of: record.files, beside: id) : nil]
            let (checks, before) = try await onDrive(placer.output) {
                // Somebody may have painted over it, and then it isn't a version of this frame any more.
                let before = candidates.compactMap(\.self).first {
                    $0.stamp != nil && FrameStamp.of($0.files, in: placer.output) == $0.stamp
                }
                return (
                    try placer.place(name, replacing: replaces, size: expected, now: now).checks, before
                )
            }
            if let before, let digest = before.digest {
                try store.record(
                    .init(
                        job: before.job, frame: before.frame, at: now, digest: digest,
                        bytes: before.bytes ?? 0, name: name, scene: before.scene))
            }
            let bytes = checks.values.reduce(0) { $0 + $1.byteCount }
            let time = record.seconds.map { " in \(Words.clock($0))" } ?? ""
            record.bytes = Int64(bytes)
            defer { note(.frame, "Frame \(record.frame) finished\(time), \(Words.disk(bytes))") }
            record.isChecked = !checks.values.contains { $0.proof == .none }
        } catch let problem as PlacementProblem {
            switch problem {
            case .notWhole, .nothingStaged, .badName:
                try giveUp(frame.frame)
                throw FrameFailure.failed(problem.description)
            // Something that isn't ours. It stays, and somebody decides once the other frames are there.
            case .exists(let files): return try await wait(record, for: files, in: placer)
            case .inTheWay: throw Stop(outcome: .inTheWay(problem.description))
            case .interrupted, .unknownRecord, .system: throw problem
            }
        }
        record.state = .done
        waiting[record.frame] = nil
        if try store.job(id)?.findings.inTheWay?.contains(record.frame) == true {
            try store.change(id) { $0.findings.noLongerInTheWay(FrameSet([record.frame])) }
        }
        // In this order, a crash in between leaves a frame that is there and only has to be written down.
        try isOver(record.frame)
        try store.record(record)
        if job.findings.unfinished?[record.frame] != nil {
            try store.change(id) { $0.findings.unfinished?[record.frame] = nil }
        }
    }

    // MARK: Files in the way

    /// The frame is rendered and stays where it is, so that one leftover file doesn't hold up all the others.
    private func wait(_ record: FrameRecord, for files: [String], in placer: FramePlacer) async throws {
        let isNew = try store.job(id)?.findings.inTheWay?.contains(record.frame) != true
        // Every frame would replace the one before, so there is no use in rendering all of them first. One file that they
        // share, beside others of their own, is no mistake.
        if isNew,
            let same = try store.frames(of: id).first(where: {
                $0.frame != record.frame && $0.state != .failed && Set($0.files) == Set(record.files)
            })
        {
            throw Stop(
                outcome: .failed(
                    "Frames \(FrameSet([same.frame, record.frame])) have the same file name, \(record.files[0]). Put the frame number into the name, and add the job again"
                ))
        }
        waiting[record.frame] = Obstacle(
            files: files, stamp: try await onDrive(placer.output) { FrameStamp.of(files, in: placer.output) })
        guard isNew else { return }
        // On record, for whoever looks at the job.
        try store.change(id) {
            $0.findings.inTheWay = ($0.findings.inTheWay ?? FrameSet()).union(FrameSet([record.frame]))
        }
        note(
            .frame,
            "Frame \(record.frame) is rendered, and waits because \(PlacementProblem.exists(files).there)")
    }

    /// Which frames still can't get into their place. The others are tried again. Reading all of them each time that the
    /// render makes room for another job would take long.
    private func stillWaiting(_ placer: FramePlacer) async throws {
        guard !waiting.isEmpty else { return }
        guard try store.job(id)?.request.replaces != true else {
            waiting = [:]
            return
        }
        let known = waiting
        waiting = try await onDrive(placer.output) {
            known.filter {
                $0.value.stamp != nil && FrameStamp.of($0.value.files, in: placer.output) == $0.value.stamp
            }
        }
    }

    /// Tries every frame again whose place may be free by now.
    private func placeWaiting(_ placer: FramePlacer) async throws {
        let before = Set(waiting.keys)
        try await stillWaiting(placer)
        guard let job = try store.job(id) else { return }
        for record in try store.frames(of: id)
        where record.state == .placing && before.contains(record.frame) && waiting[record.frame] == nil {
            try await placeAgain(record, with: placer, job: job)
        }
    }

    /// What somebody has to decide.
    private func question() -> String {
        let frames = FrameSet(waiting.keys)
        // Several frames can have a file in common.
        var seen: Set<String> = []
        let files = waiting.sorted { $0.key < $1.key }.flatMap(\.value.files).filter {
            seen.insert($0).inserted
        }
        let isOne = files.count == 1
        return
            "\(frames.count == 1 ? "Frame \(frames) is" : "Frames \(frames) are") rendered, but \(PlacementProblem.exists(files).there). Move \(isOne ? "that file" : "those files") and resume the job, or replace \(isOne ? "it and keep the previous version" : "them and keep the previous versions"):  bullpen resume \(id) --replace"
    }

    /// Looks once, before the first frame, whether the folder has frames already that may get in the way.
    private func lookAround(_ folder: String, for frames: FrameSet, _ job: JobRecord) async throws {
        guard !hasLookedAround else { return }
        hasLookedAround = true
        guard try store.frames(of: id).isEmpty, !job.request.replaces else { return }
        let output = Self.folder(folder)
        let found = try await onDrive(output) { FramesThere.of(frames, in: output) }
        guard found != job.findings.framesThere else { return }
        try store.change(id) { $0.findings.framesThere = found }
    }

    /// Whatever became of it, the frame doesn't have to render again any more.
    private func isOver(_ frame: Int, failed reason: String? = nil) throws {
        guard let again = try store.job(id)?.findings.again,
            again.frames.contains(frame) || again.earlier?[frame] != nil
        else { return }
        try store.change(id) {
            guard var again = $0.findings.again else { return }
            again.earlier?[frame] = nil
            if again.earlier?.isEmpty == true { again.earlier = nil }
            if again.frames.contains(frame), again.new?.contains(frame) != true {
                again.frames = again.frames.subtracting(FrameSet([frame]))
                if let reason {
                    again.failed = (again.failed ?? FrameSet()).union(FrameSet([frame]))
                    (again.inARow, again.reason) = ((again.inARow ?? 0) + 1, reason)
                } else {
                    (again.inARow, again.reason) = (nil, nil)
                }
            }
            $0.findings.again = again
        }
    }

    /// Somebody stopped the job before the new version got into its place. If there is an earlier one, that is still
    /// there, and the staged one is found again if nobody asks for another.
    private func stayAsBefore(_ frame: Int) throws {
        if try store.job(id)?.findings.again?.earlier?[frame] != nil { try giveUp(frame) }
    }

    /// What was staged isn't a frame. If there is an earlier version, that is still the one in place.
    private func giveUp(_ frame: Int) throws {
        guard let earlier = try store.job(id)?.findings.again?.earlier?[frame] else {
            return try store.forget([frame], of: id)
        }
        // If its move had begun already, that may still be finished, and then the new version is the one in place.
        let new = try store.frames(of: id).first {
            $0.frame == frame && $0.state == .placing && $0.digest != nil
        }
        try store.change(id, with: [earlier]) {
            $0.findings.again?.earlier?[frame] = nil
            if let new {
                $0.findings.unfinished = ($0.findings.unfinished ?? [:]).merging([frame: new]) { $1 }
            }
        }
    }

    private nonisolated func report(_ frame: Int, _ done: Int, _ total: Int) {
        now.withLock {
            guard $0?.frame == frame else { return }
            $0?.samplesDone = done
            $0?.samples = total
        }
    }
}

/// Checks output folders with a time limit.
///
/// A check that waits for an answer from macOS or a drive can't be stopped. So there is never a second one for the same
/// folder: whoever asks meanwhile waits for the first.
private final class FolderChecks: Sendable {
    static let shared = FolderChecks()

    typealias Answer = Result<OutputFolder, FolderProblem>
    /// Two jobs may expect different drives in the same place, and each needs its own answer.
    private struct Question: Hashable {
        var folder: URL
        var volume: OutputFolder.Volume?
    }
    private let asking = Mutex<[Question: [UUID: CheckedContinuation<Answer?, Never>]]>([:])

    /// `nil` when the time is up.
    func check(_ folder: URL, on volume: OutputFolder.Volume? = nil, patience: Duration) async -> Answer? {
        let ticket = UUID()
        let question = Question(folder: folder, volume: volume)
        return await withCheckedContinuation { continuation in
            let isFirst = asking.withLock {
                let isFirst = $0[question] == nil
                $0[question, default: [:]][ticket] = continuation
                return isFirst
            }
            if isFirst {
                Thread.detachNewThread { [self] in
                    let answer = Result { () throws(FolderProblem) in
                        try OutputFolder.check(folder, on: volume)
                    }
                    let waiting = asking.withLock { $0.removeValue(forKey: question) } ?? [:]
                    for one in waiting.values { one.resume(returning: answer) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + patience.seconds) { [self] in
                asking.withLock { $0[question]?.removeValue(forKey: ticket) }?.resume(returning: nil)
            }
        }
    }
}

extension SceneFacts {
    /// Of every frame, if the scene says that for all of its files.
    var size: PixelSize? {
        guard isSizeOfEveryFile, let width, let height else { return nil }
        return PixelSize(width: width, height: height)
    }
}
