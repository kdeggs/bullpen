import BullpenCore
import BullpenMac
import BullpenPrograms
import Foundation

/// A job that has its place on the Mac.
///
/// One task calls `run` and `close`, one after the other. Only `interrupt` may come from anywhere, at any moment.
public protocol Performance: Sendable {
    /// Returns when the job gives its place back. It may be called again after `.paused`.
    ///
    /// - Parameters:
    ///   - willRun: Called for every program before it runs. A program that isn't on record must not run.
    ///   - shouldPause: Asked between two frames, and before something that failed is tried again.
    func run(
        willRun: @escaping ChildProcess.WillRun, shouldPause: @escaping @Sendable () async -> Bool
    ) async -> JobRun.Outcome
    /// Ends the program between two frames. It is gone when this returns.
    func close() async
    /// Makes `run` return soon, even in the middle of a frame, and for good.
    func interrupt() async
    /// Whether a program still holds memory after `.paused`, which `close` would free.
    var isLoaded: Bool { get async }
    /// The frame that is rendering. Can be read at any moment without waiting.
    var current: JobRun.Current? { get }
    /// Whether it asks `shouldPause` because something failed and is about to be tried again.
    var isRetrying: Bool { get }
}

extension Performance {
    public nonisolated var isRetrying: Bool { false }
}

extension JobRun: Performance {}

/// Pauses that can be cut short, for good: after that, there are no more of them.
struct Rest {
    private var nap: Task<Void, Never>?
    private var isOver = false

    /// The caller waits for the value of what this returns.
    mutating func begin(_ time: Duration) -> Task<Void, Never> {
        let nap = Task { () -> Void in try? await Task.sleep(for: time) }
        if isOver { nap.cancel() }
        self.nap = nap
        return nap
    }
    mutating func cutShort() {
        isOver = true
        nap?.cancel()
    }
}

/// A script that runs in its caller's own terminal and only asked for a turn.
///
/// Bullpen never starts or stops it. The caller says when the script ended, and may offer a pause between two frames.
public actor TurnRun: Performance {
    private enum Phase {
        case waiting, granted
        case ended(JobRun.Outcome)
    }

    private var phase = Phase.waiting
    /// It had its turn at least once, so its script may be running.
    private var hasStarted = false
    private var isCancelled = false
    private var callers: [CheckedContinuation<Bool, Never>] = []
    private var running: CheckedContinuation<JobRun.Outcome, Never>?
    private var closing: [CheckedContinuation<Void, Never>] = []
    private var cancelWatchers: [CheckedContinuation<Void, Never>] = []
    private var shouldPause: (@Sendable () async -> Bool)?

    public init() {}

    /// Nothing that Bullpen could close.
    public var isLoaded: Bool { false }
    public nonisolated var current: JobRun.Current? { nil }

    public func run(
        willRun: @escaping ChildProcess.WillRun, shouldPause: @escaping @Sendable () async -> Bool
    ) async -> JobRun.Outcome {
        if case .ended(let outcome) = phase { return outcome }
        if isCancelled { return .interrupted }
        self.shouldPause = shouldPause
        phase = .granted
        hasStarted = true
        answer(true)
        return await withCheckedContinuation { running = $0 }
    }

    /// The caller waits here until it has its turn. Returns whether it does. If not, the turn was cancelled or has ended,
    /// and the script must not run.
    public func itsTurn() async -> Bool {
        switch phase {
        case .ended: return false
        case .granted: return !isCancelled
        case .waiting: break
        }
        if isCancelled { return false }
        return await withCheckedContinuation { callers.append($0) }
    }

    /// Returns once somebody cancelled the turn, or it ended. The caller stops its script then.
    public func cancelled() async -> Bool {
        if case .ended = phase { return isCancelled }
        if isCancelled { return true }
        await withCheckedContinuation { cancelWatchers.append($0) }
        return isCancelled
    }

    /// Between two frames: gives the place away if someone needs it, and waits to get it back. Returns whether the script
    /// may go on.
    public func checkpoint() async -> Bool {
        guard case .granted = phase, !isCancelled, let shouldPause else { return await itsTurn() }
        guard await shouldPause() else { return await itsTurn() }
        // It may have ended or been cancelled while it asked.
        guard case .granted = phase, !isCancelled else { return await itsTurn() }
        phase = .waiting
        finish(.paused)
        return await itsTurn()
    }

    /// The script ended, or its caller is gone.
    public func end(_ outcome: JobRun.Outcome) {
        if case .ended = phase { return }
        phase = .ended(outcome)
        finish(outcome)
        answer(false)
        for one in closing + cancelWatchers { one.resume() }
        closing = []
        cancelWatchers = []
    }

    /// Its place is only free once the script has really stopped, and only its caller knows that.
    public func interrupt() {
        isCancelled = true
        answer(false)
        for one in cancelWatchers { one.resume() }
        cancelWatchers = []
    }

    /// A script that is paused at a checkpoint stands still by itself. One that was cancelled there still has to end.
    public func close() async {
        if case .ended = phase { return }
        guard isCancelled, hasStarted else { return }
        await withCheckedContinuation { closing.append($0) }
    }

    private func answer(_ isGranted: Bool) {
        for caller in callers { caller.resume(returning: isGranted) }
        callers = []
    }
    private func finish(_ outcome: JobRun.Outcome) {
        running?.resume(returning: outcome)
        running = nil
    }
}

/// A command that can't be split into frames. It runs from start to end.
public actor CommandRun: Performance {
    private var setup: ChildProcess.Setup
    private let retries: Int
    private let pauseBeforeRetry: Duration
    private var program: ChildProcess?
    private var isInterrupted = false
    private var rest = Rest()
    private let wait = DriveWork.Wait()
    private var failures = 0

    public init(_ setup: ChildProcess.Setup, retries: Int = 3, pauseBeforeRetry: Duration = .seconds(10)) {
        self.setup = setup
        // It may start its renderer in the background and end before it.
        self.setup.waitsForChildren = true
        self.retries = retries
        self.pauseBeforeRetry = pauseBeforeRetry
    }

    public var isLoaded: Bool { program != nil }
    public nonisolated var current: JobRun.Current? { nil }

    public func run(
        willRun: @escaping ChildProcess.WillRun, shouldPause: @escaping @Sendable () async -> Bool
    ) async -> JobRun.Outcome {
        // Asked once, because it can't pause later.
        if await shouldPause() { return .paused }
        var last = ChildProcess.Ending.exited(0)
        let before = failures
        for attempt in before...max(before, retries) {
            if attempt > before, !isInterrupted {
                await rest.begin(pauseBeforeRetry).value
                // Such as after a GPU reset, which could use up every retry otherwise.
                failures = attempt
                if !isInterrupted, await shouldPause() { return .paused }
            }
            if isInterrupted { return .interrupted }
            do {
                let started = try await ChildProcess.launch(setup, wait: wait, willRun: willRun)
                program = started
                if isInterrupted { await started.stop() }
                last = await started.end()
                program = nil
            } catch let failure as ChildProcess.LaunchFailure {
                if isInterrupted { return .interrupted }
                return failure.mayPass ? .blocked(failure.sentence) : .failed(failure.sentence)
            } catch {
                return .blocked(JobRun.noRecord(error))
            }
            if isInterrupted { return .interrupted }
            if last.isSuccess { return .finished }
        }
        return .failed(FrameFailure.ended(last).sentence)
    }

    /// `run` only returns once the program is gone.
    public func close() {}
    public func interrupt() async {
        isInterrupted = true
        rest.cutShort()
        wait.cutShort()
        await program?.stop()
    }
}
