import BullpenCore
import BullpenFrames
import BullpenPrograms
import Foundation

/// Takes one job from its first frame to its last.
///
/// It keeps the render program open between frames, so a pause costs nothing while there is memory for it. Everything
/// that matters is on disk before the next step, so `run` can start over after a crash at any point.
public actor JobRun {
    public enum Outcome: Hashable, Sendable {
        /// Stopped between two frames because it was asked to. The program is still open.
        case paused
        case needsApproval
        case finished
        case failed(String)
        /// Can't go on until something outside the job changes, such as a drive that is missing. Worth trying again.
        case blocked(String)
        /// Can't go on until someone decides, because a file that isn't the job's is in the way.
        case inTheWay(String)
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
    public private(set) var current: Current?

    private let store: Store
    private let worker: any FrameWorker
    private let rules: Rules
    private let clock: @Sendable () -> Date
    /// Names of staging folders that other jobs are using, which may be in the same output folder.
    private let othersStaging: @Sendable () async -> Set<String>
    private var isOpen = false
    private var isAborted = false
    private var scene: SceneVersion?

    public init(
        _ id: JobID, store: Store, worker: any FrameWorker, rules: Rules = Rules(),
        clock: @escaping @Sendable () -> Date = { Date() },
        othersStaging: @escaping @Sendable () async -> Set<String> = { [] }
    ) {
        self.id = id
        self.store = store
        self.worker = worker
        self.rules = rules
        self.clock = clock
        self.othersStaging = othersStaging
    }

    /// Renders until the job ends, needs someone, or `shouldPause` says so between two frames.
    public func run(shouldPause: @escaping @Sendable () async -> Bool) async -> Outcome {
        do {
            return try await render(shouldPause)
        } catch let stop as Stop {
            await close()
            return stop.outcome
        } catch {
            await close()
            return .blocked("Bullpen can't keep its own record of this job: \(error)")
        }
    }

    /// Lets the program go, after what it is doing.
    public func close() async {
        isOpen = false
        await worker.close()
    }

    /// Ends the program in the middle of a frame. Finished frames stay.
    public func abort() async {
        isAborted = true
        await worker.abort()
        await close()
    }

    /// The process group of the open program.
    public var group: pid_t? { get async { await worker.program?.id } }

    private struct Stop: Error { let outcome: Outcome }

    // MARK: The loop

    private func render(_ shouldPause: @Sendable () async -> Bool) async throws -> Outcome {
        guard var job = try store.job(id) else { return .failed("The job is gone") }
        // A missing drive is noticed before the scene loads for nothing.
        if let known = job.request.folder ?? job.findings.folder { try await check(Self.folder(known)) }
        if !isOpen { job = try await open() }
        guard let folder = job.findings.folder else {
            throw Stop(
                outcome: .failed("Bullpen doesn't know where the frames go. Give the job an output folder"))
        }
        let placer = FramePlacer(output: Self.folder(folder))
        try await check(placer.output)
        try await pickUp(placer)

        let order = FrameOrder(
            frames: job.request.frames ?? job.findings.scene?.frames ?? FrameSet(),
            testFrames: job.request.testFrames ?? FrameSet(),
            firstFrames: job.request.firstFrames ?? FrameSet())
        var failedInARow = 0
        while true {
            let known = try store.frames(of: id)
            let next = order.next(
                done: FrameSet(known.filter { $0.state == .done }.map(\.frame)),
                setAside: FrameSet(known.filter { $0.state == .failed }.map(\.frame)),
                isApproved: job.isApproved)
            switch next {
            case .needsApproval:
                await close()
                return .needsApproval
            case .ended(let setAside):
                await close()
                return setAside.isEmpty ? .finished : .failed(Self.sentence(setAside))
            case .render(let frame):
                if await shouldPause() { return .paused }
                if try await render(frame, with: placer) {
                    failedInARow = 0
                } else {
                    failedInARow += 1
                    if failedInARow == rules.hopeless {
                        await close()
                        return .failed("The last \(failedInARow) frames all failed. The log says why")
                    }
                }
                // Someone may have approved or changed the job meanwhile.
                job = try store.job(id) ?? job
            }
        }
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
            let began = clock()
            do {
                let facts = try await worker.open()
                isOpen = true
                // The program has the scene in memory now, so this is the version it renders from here on.
                scene =
                    facts.files.isEmpty ? nil : SceneVersion.of(files: facts.files.map { URL(filePath: $0) })
                let loading = clock().timeIntervalSince(began)
                let job = try store.change(id) {
                    $0.findings.scene = facts
                    $0.findings.loadingSeconds = loading
                    $0.findings.folder = $0.request.folder ?? facts.folder
                }
                guard let job else { throw Stop(outcome: .failed("The job is gone")) }
                return job
            } catch FrameFailure.impossible(let message) {
                throw Stop(outcome: .failed(message))
            } catch let failure as ChildProcess.LaunchFailure {
                throw Stop(outcome: .failed(failure.sentence))
            } catch let failure as FrameFailure {
                guard attempt < rules.retries else { throw Stop(outcome: .failed(failure.sentence)) }
                try? await Task.sleep(for: rules.pauseBeforeRetry)
            }
        }
        fatalError("The loop above only ends by returning or throwing")
    }

    /// macOS may be asking someone whether Bullpen can open the folder. That can take all night, so this gives up.
    private func check(_ folder: URL) async throws {
        let patience = rules.folderPatience
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<OutputFolder, FolderProblem>?, Never>) in
            let once = Once(continuation)
            Thread.detachNewThread {
                once.resume(Result { () throws(FolderProblem) in try OutputFolder.check(folder) })
            }
            let seconds = Double(patience.components.seconds) + Double(patience.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { once.resume(nil) }
        }
        switch result {
        case nil:
            throw Stop(
                outcome: .blocked(
                    "Waiting for macOS to allow access to \(folder.path(percentEncoded: false))"))
        case .failure(let problem): throw Stop(outcome: .blocked(problem.description))
        case .success:
            // The check cleans up after itself, so the folder may not exist yet.
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch { throw Stop(outcome: .blocked(error.localizedDescription)) }
        }
    }

    /// Finishes what a crash interrupted, and compares the record with the files.
    private func pickUp(_ placer: FramePlacer) async throws {
        do {
            _ = try placer.recover(keeping: await othersStaging())
        } catch {
            throw Stop(outcome: .blocked("\(error)"))
        }
        for record in try store.frames(of: id) where record.state != .failed {
            let files = record.files.map { placer.output.appending(path: $0) }
            let isThere: Bool =
                switch record.state {
                // It was read in full before. Now it only has to be there.
                case .done:
                    files.allSatisfy {
                        FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
                    }
                // The crash came between moving it and recording it, so it is read again.
                case .placing: !files.isEmpty && files.allSatisfy { (try? FrameFile.read($0)) != nil }
                case .failed: true
                }
            if !isThere {
                try store.forget([record.frame], of: id)
            } else if record.state == .placing {
                var done = record
                done.state = .done
                try store.record(done)
            }
        }
    }

    // MARK: One frame

    /// Returns whether the frame is in place. If not, it was set aside.
    private func render(_ frame: Int, with placer: FramePlacer) async throws -> Bool {
        let name = "job\(id)-\(frame)"
        defer { current = nil }
        for attempt in 1...(rules.retries + 1) {
            if attempt > 1 { try? await Task.sleep(for: rules.pauseBeforeRetry) }
            if isAborted { throw Stop(outcome: .failed("Cancelled")) }
            let began = clock()
            current = Current(frame: frame, began: began)
            do {
                if !isOpen { _ = try await open() }
                try placer.clearStagingFolder(for: name)
                let staging = try placer.makeStagingFolder(for: name)
                let files = try await worker.render(frame, into: staging.path(percentEncoded: false)) {
                    [weak self] done, total in
                    Task { await self?.report(frame, done, total) }
                }
                var record = FrameRecord(
                    job: id, frame: frame, state: .placing, files: files, attempts: attempt, scene: scene?.id,
                    at: clock())
                record.seconds = clock().timeIntervalSince(began)
                // From here on a crash can leave the file in place without a record that it is done.
                try store.record(record)
                try place(name, with: placer, frame: frame)
                record.state = .done
                try store.record(record)
                return true
            } catch FrameFailure.ended {
                isOpen = false
            } catch is FrameFailure {
                continue
            } catch PlacementProblem.notWhole, PlacementProblem.nothingStaged {
                try store.forget([frame], of: id)
            } catch let problem as PlacementProblem {
                throw Stop(outcome: .blocked(problem.description))
            }
        }
        try placer.clearStagingFolder(for: name)
        try store.record(
            FrameRecord(
                job: id, frame: frame, state: .failed, files: [], attempts: rules.retries + 1,
                scene: scene?.id,
                at: clock()))
        return false
    }

    private func place(_ name: String, with placer: FramePlacer, frame: Int) throws {
        do {
            _ = try placer.place(name, now: clock())
        } catch let problem as PlacementProblem {
            switch problem {
            case .notWhole, .nothingStaged: throw problem
            case .exists:
                // Someone else's file. Theirs stays, and the job waits until they decide.
                try store.forget([frame], of: id)
                throw Stop(outcome: .inTheWay(problem.description))
            default: throw Stop(outcome: .blocked(problem.description))
            }
        }
    }

    private func report(_ frame: Int, _ done: Int, _ total: Int) {
        guard current?.frame == frame else { return }
        current?.samplesDone = done
        current?.samples = total
    }
}

/// Answers once, whoever comes first.
private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func resume(_ value: Value) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}
