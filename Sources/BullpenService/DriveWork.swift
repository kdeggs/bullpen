import Foundation
import Synchronization

/// Reads and moves files for jobs, away from the jobs themselves. A drive that doesn't answer can hold up a call
/// forever, and the job must be able to give up and let others go ahead.
///
/// Work in one folder happens in the order it was asked for. Work that has begun can't be stopped. It goes on alone when
/// nobody waits for it any more, and later work in that folder comes after it. Work that nobody waits for any more
/// doesn't begin.
final class DriveWork: Sendable {
    static let shared = DriveWork()
    private let queues = Mutex<[String: DispatchQueue]>([:])

    /// Someone who waits for work, one piece after the other. It can be told from anywhere to stop waiting, for good.
    final class Wait: Sendable {
        private let state = Mutex<(isOver: Bool, giveUp: (@Sendable () -> Void)?)>((false, nil))

        func cutShort() {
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
            // It was cut short just before.
            if isOver { giveUp() }
        }
        fileprivate func end() { state.withLock { $0.giveUp = nil } }
    }

    /// Returns `nil` when the time is up, or when `wait` was cut short.
    func run<Value: Sendable>(
        in folder: URL, patience: Duration, wait: Wait, _ work: @escaping @Sendable () throws -> Value
    ) async -> Result<Value, any Error>? {
        let path = folder.standardized.path(percentEncoded: false)
        let queue = queues.withLock { queues in
            if let known = queues[path] { return known }
            let new = DispatchQueue(label: "Files in \(path)")
            queues[path] = new
            return new
        }
        defer { wait.end() }
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            wait.begin { once.resume(nil) }
            queue.async {
                guard !once.isAnswered else { return }
                once.resume(Result { try work() })
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + patience.seconds) { once.resume(nil) }
        }
    }

    /// Whether a folder can be opened. macOS may ask someone first, and a drive may not answer.
    func answers(_ folder: String, patience: Duration, wait: Wait) async -> Bool {
        let answer = await run(in: URL(filePath: folder), patience: patience, wait: wait) {
            if let opened = opendir(folder) {
                _ = readdir(opened)
                closedir(opened)
            }
        }
        // Whatever is wrong with it, starting the program says so. It only mustn't take forever.
        return answer != nil
    }
}

/// Answers once, whoever comes first.
final class Once<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, Never>?>

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = Mutex(continuation) }

    var isAnswered: Bool { continuation.withLock { $0 == nil } }

    func resume(_ value: Value) {
        let waiting = continuation.withLock { waiting in
            defer { waiting = nil }
            return waiting
        }
        waiting?.resume(returning: value)
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
