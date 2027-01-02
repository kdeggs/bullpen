import Darwin
import Foundation
import Synchronization

/// Asks the service. The app and the command both use this and nothing else.
public final class Client: Sendable {
    /// Why the service can't be reached.
    public enum Unreachable: Error, Hashable, Sendable {
        case notRunning
        /// The service may well be there, but this program isn't allowed to connect. Sandboxes of agents do that.
        case notAllowed
        case other(String)
    }

    private struct State {
        var next = 1
        var waiting: [Int: CheckedContinuation<Data?, Never>] = [:]
        var isClosed = false
        var serviceVersion: ProtocolVersion?
    }

    private let connection: Connection
    private let state = Mutex(State())

    public init(path: String) throws(Unreachable) {
        guard let address = SocketAddress(path) else { throw .other("\(path) is too long for a socket") }
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        guard file >= 0 else { throw .other(String(cString: strerror(errno))) }
        guard address.use({ connect(file, $0, $1) }) == 0 else {
            let code = errno
            Darwin.close(file)
            switch code {
            case ENOENT, ECONNREFUSED: throw .notRunning
            case EPERM, EACCES: throw .notAllowed
            default: throw .other(String(cString: strerror(code)))
            }
        }
        connection = Connection(file, longestLine: Wire.longestAnswer)
        let lines = connection.lines
        Task { [weak self] in
            do { for try await line in lines { self?.hand(over: line) } } catch {}
            self?.end()
        }
    }

    /// The version that the service speaks. Nobody knows before its first answer.
    public var serviceVersion: ProtocolVersion? { state.withLock { $0.serviceVersion } }

    deinit { connection.close() }

    /// Leaves. Open questions end with `Unreachable.notRunning`.
    public func close() { connection.close() }

    /// Several questions can be open at the same time. Throws a `Problem` if the service refuses, and
    /// `Unreachable.notRunning` if it goes away before it answers.
    public func ask<A: Ask>(_ ask: A) async throws -> A.Answer {
        let id = state.withLock { state in
            defer { state.next += 1 }
            return state.next
        }
        let line = try Wire.line(asking: ask, id: id)
        let answer = await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isClosed { state.waiting[id] = continuation }
                return !state.isClosed
            }
            guard isOpen else { return continuation.resume(returning: nil) }
            // Waiting comes first, because the answer may be faster than this.
            Task { do { try await connection.send(line) } catch { end() } }
        }
        guard let answer else { throw Unreachable.notRunning }
        if serviceVersion == nil {
            let version = Wire.version(of: answer)
            state.withLock { $0.serviceVersion = version }
        }
        return try Wire.answer(to: A.self, from: answer)
    }

    private func hand(over line: Data) {
        guard let id = Wire.id(of: line) else { return }
        state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(returning: line)
    }

    private func end() {
        let waiting = state.withLock { state in
            state.isClosed = true
            defer { state.waiting = [:] }
            return state.waiting
        }
        for one in waiting.values { one.resume(returning: nil) }
    }
}
