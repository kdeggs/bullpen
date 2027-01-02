import Foundation
import Synchronization

/// Does what may wait for a drive, away from whoever needs it. A drive that doesn't answer, or macOS waiting for someone
/// to allow access, can hold up a call forever, and a job must be able to give up and let others go ahead.
///
/// Work in one place happens in the order it was asked for. Work that has begun can't be stopped. It goes on alone when
/// nobody waits for it any more, and later work in that place comes after it. Work that nobody waits for any more doesn't
/// begin.
package final class DriveWork: Sendable {
    package static let shared = DriveWork()
    private let queues = Mutex<[String: DispatchQueue]>([:])

    package init() {}

    /// Someone who waits for work, one piece after the other. It can be told from anywhere to stop waiting, for good.
    package final class Wait: Sendable {
        private let state = Mutex<(isOver: Bool, giveUp: (@Sendable () -> Void)?)>((false, nil))

        package init() {}

        package func cutShort() {
            let giveUp = state.withLock { state in
                state.isOver = true
                return state.giveUp
            }
            giveUp?()
        }
        fileprivate func begin(_ giveUp: @escaping @Sendable () -> Void) {
            let isOver = state.withLock { state in
                state.giveUp = giveUp
                return state.isOver
            }
            // `cutShort` came before there was anything to give up.
            if isOver { giveUp() }
        }
        fileprivate func end() { state.withLock { $0.giveUp = nil } }
    }

    /// Nobody waits any more for what was about to happen.
    package struct GivenUp: Error {}

    /// Returns `nil` when the time is up, or when `wait` was cut short.
    ///
    /// - Parameters:
    ///   - place: What the work has in common with other work that must not happen at the same time, such as a folder.
    ///   - work: Calls what it is given right before the point of no return. That throws if nobody waits any more. If it
    ///     doesn't, the caller waits for the result, however long it takes from there.
    package func run<Value: Sendable>(
        in place: String, patience: Duration, wait: Wait,
        committing work: @escaping @Sendable (_ commit: @escaping @Sendable () throws -> Void) throws -> Value
    ) async -> Result<Value, any Error>? {
        let queue = queues.withLock { queues in
            if let known = queues[place] { return known }
            let new = DispatchQueue(label: place)
            queues[place] = new
            return new
        }
        defer { wait.end() }
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation)
            wait.begin { answer.giveUp() }
            queue.async {
                guard !answer.isOver else { return }
                answer.give(Result { try work { if !answer.commit() { throw GivenUp() } } })
            }
            TimeLimit.after(patience) { answer.giveUp() }
        }
    }

    /// Reads or moves files in a folder.
    package func run<Value: Sendable>(
        in folder: URL, patience: Duration, wait: Wait, _ work: @escaping @Sendable () throws -> Value
    ) async -> Result<Value, any Error>? {
        await run(in: folder, patience: patience, wait: wait, committing: { _ in try work() })
    }

    package func run<Value: Sendable>(
        in folder: URL, patience: Duration, wait: Wait,
        committing work: @escaping @Sendable (_ commit: @escaping @Sendable () throws -> Void) throws -> Value
    ) async -> Result<Value, any Error>? {
        // The same folder, whether or not it was written with a slash at the end.
        let place = "Files in /\(folder.standardized.pathComponents.dropFirst().joined(separator: "/"))"
        return await run(in: place, patience: patience, wait: wait, committing: work)
    }
}

/// Answers once: with a result, or with `nil` when someone gives up before that.
private final class Answer<Value: Sendable>: Sendable {
    private let state: Mutex<(caller: CheckedContinuation<Value?, Never>?, isCommitted: Bool)>

    init(_ caller: CheckedContinuation<Value?, Never>) { state = Mutex((caller, false)) }

    var isOver: Bool { state.withLock { $0.caller == nil } }

    /// From here on, nobody can give up. Returns whether it isn't too late for that.
    func commit() -> Bool {
        state.withLock { state in
            state.isCommitted = state.caller != nil
            return state.isCommitted
        }
    }
    func give(_ value: Value) { take(evenIfCommitted: true)?.resume(returning: value) }
    func giveUp() { take(evenIfCommitted: false)?.resume(returning: nil) }

    private func take(evenIfCommitted: Bool) -> CheckedContinuation<Value?, Never>? {
        state.withLock { state in
            guard evenIfCommitted || !state.isCommitted else { return nil }
            defer { state.caller = nil }
            return state.caller
        }
    }
}

/// Ends a wait on time, however busy this program is.
///
/// The queues that everybody shares start nothing new while as many of their threads are at work as the Mac has cores.
/// This one always gets a thread.
package enum TimeLimit {
    private static let queue = DispatchQueue(label: "Time limits")

    /// - Parameter work: Has to be short, because the other limits wait for it.
    package static func after(_ time: Duration, _ work: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + time.seconds, execute: work)
    }
}

extension Duration {
    package var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
