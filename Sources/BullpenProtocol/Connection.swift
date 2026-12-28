import Darwin
import Foundation

/// Two ends of one conversation between the service and a client. Every message is one line.
public final class Connection: Sendable {
    /// The program at the other end.
    public struct Peer: Hashable, Sendable {
        public var user: uid_t
        public var process: pid_t
    }

    public enum Failure: Error, Hashable, Sendable {
        /// The other end closed the connection, or stopped reading.
        case closed
        /// More than `Wire.longestLine` without an end.
        case lineTooLong
    }

    private let file: Int32
    private let writing = NSLock()
    public let peer: Peer?

    /// Takes over an open socket, and closes it at the end.
    ///
    /// - Parameter patience: How long the other end may take to read before it counts as gone.
    init(_ file: Int32, patience: Duration = .seconds(10)) {
        self.file = file
        // Writing to a program that is gone must be an error here, not a signal that ends this one.
        var on: Int32 = 1
        setsockopt(file, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let (seconds, rest) = patience.components
        var limit = timeval(tv_sec: Int(seconds), tv_usec: Int32(rest / 1_000_000_000_000))
        setsockopt(file, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(file, F_SETFD, FD_CLOEXEC)
        peer = Self.peer(of: file)
    }

    deinit { Darwin.close(file) }

    private static func peer(of file: Int32) -> Peer? {
        var (user, group) = (uid_t(), gid_t())
        var process = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(file, &user, &group) == 0,
            getsockopt(file, SOL_LOCAL, LOCAL_PEERPID, &process, &size) == 0
        else { return nil }
        return Peer(user: user, process: process)
    }

    /// Sends one message. Safe to call from several places at once.
    public func send(_ line: Data) throws(Failure) {
        let isSent = writing.withLock {
            (line + Data("\n".utf8)).withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = write(file, bytes.baseAddress! + sent, bytes.count - sent)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { return false }
                    sent += count
                }
                return true
            }
        }
        guard isSent else {
            // Half a line may be out, so nothing after it would make sense.
            close()
            throw .closed
        }
    }

    /// Ends the conversation. `lines` ends too, at both ends.
    public func close() { shutdown(file, SHUT_RDWR) }

    /// What the other end sends, line by line, until it closes the connection. Only one caller may read.
    ///
    /// Stopping to listen ends the conversation.
    public var lines: AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in self?.close() }
            Thread.detachNewThread { [self] in
                var rest = Data()
                var buffer = [UInt8](repeating: 0, count: 64 << 10)
                while true {
                    let count = read(file, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { return continuation.finish() }
                    var part = buffer[..<count]
                    while let end = part.firstIndex(of: UInt8(ascii: "\n")) {
                        rest += part[..<end]
                        guard rest.count <= Wire.longestLine else {
                            return continuation.finish(throwing: Failure.lineTooLong)
                        }
                        if !rest.isEmpty { continuation.yield(rest) }
                        rest = Data()
                        part = part[(end + 1)...]
                    }
                    rest += part
                    guard rest.count <= Wire.longestLine else {
                        return continuation.finish(throwing: Failure.lineTooLong)
                    }
                }
            }
        }
    }
}

/// The address of a socket file.
struct SocketAddress {
    private var address = sockaddr_un()

    /// macOS allows 103 bytes, and says nothing useful about a longer path.
    init?(_ path: String) {
        let bytes = Array(path.utf8)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < room, !bytes.contains(0) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    }

    func use(_ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        withUnsafePointer(to: address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                call($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
