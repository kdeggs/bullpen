import BullpenCore
import BullpenPrograms
import Foundation

/// A job that has its place on the Mac. `run` returns when it gives the place back.
public protocol Performance: Sendable {
    func run(shouldPause: @escaping @Sendable () async -> Bool) async -> JobRun.Outcome
    /// Ends the program, so its memory is free.
    func close() async
    /// Ends it right away, even in the middle of a frame.
    func abort() async
    /// The process group to measure, or `nil` while nothing is open.
    var group: pid_t? { get async }
    var current: JobRun.Current? { get async }
}

extension JobRun: Performance {}

/// A script that runs in its caller's own terminal and only asked for a turn.
///
/// Bullpen never starts or stops it. The caller says when the script ended, and may offer a pause between two frames.
public actor TurnRun: Performance {
    private var isGranted = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var running: CheckedContinuation<JobRun.Outcome, Never>?
    private var ending: JobRun.Outcome?
    private var shouldPause: (@Sendable () async -> Bool)?
    private var callerGroup: pid_t?

    public init() {}

    public var group: pid_t? { callerGroup }
    public var current: JobRun.Current? { nil }

    public func run(shouldPause: @escaping @Sendable () async -> Bool) async -> JobRun.Outcome {
        if let ending { return ending }
        self.shouldPause = shouldPause
        isGranted = true
        for caller in waiting { caller.resume() }
        waiting = []
        return await withCheckedContinuation { running = $0 }
    }

    /// The caller waits here for its turn. Returns at once when it already has it.
    public func turn(for group: pid_t?) async {
        callerGroup = group
        guard !isGranted, ending == nil else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Between two frames: gives the place away if someone needs it, and waits to get it back.
    public func checkpoint() async {
        guard isGranted, let shouldPause, await shouldPause(), isGranted else { return }
        isGranted = false
        finish(.paused)
        await withCheckedContinuation { waiting.append($0) }
    }

    /// The script ended, or its caller is gone.
    public func end(_ outcome: JobRun.Outcome) {
        guard ending == nil else { return }
        ending = outcome
        isGranted = false
        finish(outcome)
        for caller in waiting { caller.resume() }
        waiting = []
    }

    private func finish(_ outcome: JobRun.Outcome) {
        running?.resume(returning: outcome)
        running = nil
    }

    /// The script isn't Bullpen's to end.
    public func close() {}
    public func abort() { end(.failed("Cancelled")) }
}

/// A command that can't be split into frames. It runs from start to end.
public actor CommandRun: Performance {
    private let setup: ChildProcess.Setup
    private let retries: Int
    private let pauseBeforeRetry: Duration
    private var program: ChildProcess?
    private var isAborted = false

    public init(_ setup: ChildProcess.Setup, retries: Int = 3, pauseBeforeRetry: Duration = .seconds(10)) {
        self.setup = setup
        self.retries = retries
        self.pauseBeforeRetry = pauseBeforeRetry
    }

    public var group: pid_t? { program?.id }
    public var current: JobRun.Current? { nil }

    public func run(shouldPause: @escaping @Sendable () async -> Bool) async -> JobRun.Outcome {
        var last = ChildProcess.Ending.exited(0)
        for attempt in 0...retries {
            if attempt > 0 { try? await Task.sleep(for: pauseBeforeRetry) }
            if isAborted { return .failed("Cancelled") }
            do {
                let started = try ChildProcess(setup)
                program = started
                last = await started.end()
                program = nil
            } catch {
                return .failed((error as? ChildProcess.LaunchFailure)?.sentence ?? "\(error)")
            }
            if last.isSuccess { return .finished }
        }
        return .failed(FrameFailure.ended(last).sentence)
    }

    public func close() {}
    public func abort() async {
        isAborted = true
        await program?.stop()
    }
}
