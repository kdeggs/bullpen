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

        public init() {}
    }

    /// The frame that is rendering now.
    public struct Current: Hashable, Sendable {
        public var frame: Int
        public var began: Date
        public var samplesDone: Int?
        public var samples: Int?
    }

    private let queue = DispatchSerialQueue(label: "Job")
    /// Reading and moving frames can wait for a drive for a long time, so it happens away from everything else.
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public let id: JobID
    private let now = Mutex<Current?>(nil)
    public nonisolated var current: Current? { now.withLock { $0 } }

    private let store: Store
    private let worker: any FrameWorker
    private let rules: Rules
    private let clock: @Sendable () -> Date
    private let startOfMac: Date?
    private var willRun: ChildProcess.WillRun = { _ in }
    private var isOpen = false
    private var isInterrupted = false
    private var rest = Rest()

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
        var outcome: Outcome
        do {
            outcome = try await render(shouldPause)
        } catch let stop as Stop {
            outcome = stop.outcome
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
        await worker.interrupt()
    }

    public var isLoaded: Bool { get async { await worker.program != nil } }

    private struct Stop: Error { let outcome: Outcome }

    private func goOn() throws {
        if isInterrupted { throw Stop(outcome: .interrupted) }
    }

    // MARK: The loop

    private func render(_ shouldPause: @Sendable () async -> Bool) async throws -> Outcome {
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
            let known = try store.frames(of: id)
            let next = FrameOrder(
                frames: frames, testFrames: job.request.testFrames ?? FrameSet(),
                firstFrames: job.request.firstFrames ?? FrameSet()
            ).next(
                done: FrameSet(known.filter { $0.state == .done }.map(\.frame)),
                setAside: FrameSet(known.filter { $0.state == .failed }.map(\.frame)),
                isApproved: job.isApproved)
            switch next {
            case .needsApproval: return .needsApproval
            case .ended(let setAside):
                return setAside.isEmpty ? .finished : .failed(Self.sentence(setAside))
            case .render(let frame):
                let failed = Self.failedInARow(known)
                if failed >= rules.hopeless {
                    return .failed("The last \(failed) frames all failed. The log says why")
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

    private static func sentence(_ setAside: FrameSet) -> String {
        setAside.count == 1
            ? "Frame \(setAside) failed on every retry. The rest is finished"
            : "Frames \(setAside) failed on every retry. The rest is finished"
    }

    // MARK: Before the first frame

    private func open() async throws -> JobRecord {
        for attempt in 0... {
            if attempt > 0 { await rest.begin(rules.pauseBeforeRetry).value }
            try goOn()
            let began = clock()
            do {
                let facts = try await worker.open(willRun: willRun)
                isOpen = true
                // The program has the scene in memory now, so this is the version it renders from here on.
                let files = facts.files.map { URL(filePath: $0) }
                let version = files.isEmpty ? nil : SceneVersion.of(files: files).id
                let loading = clock().timeIntervalSince(began)
                let job = try store.change(id) {
                    $0.findings.scene = facts
                    $0.findings.version = version
                    $0.findings.loadingSeconds = loading
                    $0.findings.folder = $0.request.folder ?? facts.folder
                }
                guard let job else { throw Stop(outcome: .failed("The job is gone")) }
                return job
            } catch FrameFailure.impossible(let message) {
                throw Stop(outcome: .failed(message))
            } catch let failure as ChildProcess.LaunchFailure {
                throw Self.stop(for: failure)
            } catch let failure as FrameFailure {
                try goOn()
                guard attempt < rules.retries else { throw Stop(outcome: .failed(failure.sentence)) }
            }
        }
        fatalError("The loop above only ends by returning or throwing")
    }

    private static func stop(for failure: ChildProcess.LaunchFailure) -> Stop {
        Stop(outcome: failure.mayPass ? .blocked(failure.sentence) : .failed(failure.sentence))
    }

    /// Makes sure that frames can be saved in the folder, and finishes what a crash interrupted there.
    private func prepare(_ path: String) async throws {
        let folder = Self.folder(path)
        _ = try await check(folder)
        do {
            // The check cleans up after itself, so the folder may not exist yet.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch { throw Stop(outcome: .blocked(error.localizedDescription)) }
        try pickUp(FramePlacer(output: folder))
    }

    /// macOS may be asking someone whether Bullpen can open the folder. That can take all night, so this gives up.
    private func check(_ folder: URL) async throws -> OutputFolder {
        switch await FolderChecks.shared.check(folder, patience: rules.folderPatience) {
        case nil:
            throw Stop(
                outcome: .blocked(
                    "Waiting for macOS to allow access to \(folder.path(percentEncoded: false))"))
        case .failure(let problem): throw Stop(outcome: .blocked(problem.description))
        case .success(let found): return found
        }
    }

    // MARK: After a crash

    private func stagingName(_ frame: Int) -> String { "job\(id)-\(frame)" }

    /// The job and frame a staging folder is for.
    private static func owner(of staging: String) -> (job: JobID, frame: Int)? {
        guard let match = staging.wholeMatch(of: /job(\d+)-(-?\d+)/), let job = Int(match.1),
            let frame = Int(match.2)
        else { return nil }
        return (JobID(job), frame)
    }

    /// Finishes what a crash interrupted, and compares the record with the files.
    private func pickUp(_ placer: FramePlacer) throws {
        do {
            try useFinishedFrames(placer)
            _ = try placer.recover { name in
                guard let owner = Self.owner(of: name) else { return false }
                // Another job may be rendering into the same folder right now.
                return try owner.job == id || store.job(owner.job)?.state.hasEnded ?? true
            }
        } catch let problem as PlacementProblem {
            throw Stop(outcome: .blocked(problem.description))
        }
        for record in try store.frames(of: id) {
            let files = record.files.map { placer.output.appending(path: $0) }
            switch record.state {
            case .failed: break
            case .done:
                // It was read in full before. Now it only has to be there.
                let areThere = files.allSatisfy {
                    FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
                }
                if !areThere { try store.forget([record.frame], of: id) }
            case .placing:
                // The crash came around the move. The name alone doesn't say whose file is there now.
                let digest = try? FrameDigest.of(record.files, in: placer.output)
                if !files.isEmpty, digest != nil, digest == record.digest {
                    var done = record
                    done.state = .done
                    try store.record(done)
                } else {
                    try store.forget([record.frame], of: id)
                }
            }
        }
    }

    /// A program that outlives the service still finishes its frame. Nobody was there to place it, so that happens now.
    private func useFinishedFrames(_ placer: FramePlacer) throws {
        guard let startOfMac, let job = try store.job(id) else { return }
        let known = Set(try store.frames(of: id).map(\.frame))
        for name in try placer.finished(since: startOfMac) {
            guard let owner = Self.owner(of: name), owner.job == id, !known.contains(owner.frame) else {
                continue
            }
            do {
                try place(owner.frame, with: placer, job: job, attempts: 1, seconds: nil)
            } catch PlacementProblem.notWhole, PlacementProblem.nothingStaged {
                // Not usable after all, so it renders again.
                try store.forget([owner.frame], of: id)
            }
        }
    }

    // MARK: One frame

    /// Afterwards the frame is in place, or set aside.
    private func render(_ frame: Int, with placer: FramePlacer) async throws {
        let name = stagingName(frame)
        defer { now.withLock { $0 = nil } }
        for attempt in 1...(rules.retries + 1) {
            if attempt > 1 { await rest.begin(rules.pauseBeforeRetry).value }
            try goOn()
            if !isOpen { _ = try await open() }
            let began = clock()
            now.withLock { $0 = Current(frame: frame, began: began) }
            do {
                try placer.clearStagingFolder(for: name)
                let staging = try placer.makeStagingFolder(for: name)
                try await worker.render(frame, into: staging.path(percentEncoded: false)) {
                    [weak self] done, total in
                    self?.report(frame, done, total)
                }
                guard let job = try store.job(id) else { throw Stop(outcome: .failed("The job is gone")) }
                try place(
                    frame, with: placer, job: job, attempts: attempt,
                    seconds: clock().timeIntervalSince(began))
                return
            } catch let failure as FrameFailure {
                if case .failed = failure {} else { isOpen = false }
            } catch let failure as ChildProcess.LaunchFailure {
                try? placer.clearStagingFolder(for: name)
                throw Self.stop(for: failure)
            } catch PlacementProblem.notWhole, PlacementProblem.nothingStaged {
                try store.forget([frame], of: id)
            } catch let problem as PlacementProblem {
                throw Stop(outcome: .blocked(problem.description))
            }
            // Before the next try, because a half-saved frame may be what fills the drive.
            let found: Result<OutputFolder, any Error>
            do { found = .success(try await check(placer.output)) } catch { found = .failure(error) }
            try? placer.clearStagingFolder(for: name)
            try goOn()
            if try found.get().freeBytes < rules.tooLittleSpace {
                let folder = FolderProblem(folder: placer.output.lastPathComponent, kind: .full)
                throw Stop(outcome: .blocked(folder.description))
            }
        }
        try store.record(
            FrameRecord(
                job: id, frame: frame, state: .failed, files: [], attempts: rules.retries + 1,
                scene: try store.job(id)?.findings.version, at: clock()))
    }

    /// Checks a staged frame, moves it into the output folder and records it.
    private func place(
        _ frame: Int, with placer: FramePlacer, job: JobRecord, attempts: Int, seconds: Double?
    ) throws {
        let name = stagingName(frame)
        var record = FrameRecord(
            job: id, frame: frame, state: .placing, files: try placer.staged(name), seconds: seconds,
            attempts: attempts, scene: job.findings.version, at: clock())
        guard !record.files.isEmpty else { throw PlacementProblem.nothingStaged(name) }
        record.digest = try placer.digest(name)
        // From here on a crash can leave the file in place without a record that it is done.
        try store.record(record)
        var size: PixelSize?
        if let scene = job.findings.scene, scene.isSizeOfEveryFile, let width = scene.width,
            let height = scene.height
        {
            size = PixelSize(width: width, height: height)
        }
        do {
            let (_, checks) = try placer.place(name, size: size, now: clock())
            record.isChecked = !checks.values.contains { $0.proof == .none }
        } catch PlacementProblem.exists(let files) {
            // Someone else's file. Theirs stays, and the job waits until they decide.
            try store.forget([frame], of: id)
            throw Stop(outcome: .inTheWay(PlacementProblem.exists(files).description))
        }
        record.state = .done
        try store.record(record)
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
    private let asking = Mutex<[URL: [UUID: CheckedContinuation<Answer?, Never>]]>([:])

    /// `nil` when the time is up.
    func check(_ folder: URL, patience: Duration) async -> Answer? {
        let ticket = UUID()
        return await withCheckedContinuation { continuation in
            let isFirst = asking.withLock {
                let isFirst = $0[folder] == nil
                $0[folder, default: [:]][ticket] = continuation
                return isFirst
            }
            if isFirst {
                Thread.detachNewThread { [self] in
                    let answer = Result { () throws(FolderProblem) in try OutputFolder.check(folder) }
                    let waiting = asking.withLock { $0.removeValue(forKey: folder) } ?? [:]
                    for one in waiting.values { one.resume(returning: answer) }
                }
            }
            let seconds = Double(patience.components.seconds) + Double(patience.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
                asking.withLock { $0[folder]?.removeValue(forKey: ticket) }?.resume(returning: nil)
            }
        }
    }
}
