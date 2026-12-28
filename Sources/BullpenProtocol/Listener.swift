import Darwin
import Foundation

/// Where the service waits for clients: a socket file that only its owner can open.
public final class Listener: Sendable {
    public enum Failure: Error, Hashable, Sendable {
        case pathTooLong(String)
        /// Something that isn't a socket has this name.
        case inTheWay(String)
        case system(path: String, code: Int32)
    }

    private let file: Int32
    private let path: String
    /// The socket file this listener made. Another one may have the name later.
    private let number: UInt64

    /// Only one service may use a path at a time. `Store` takes care of that, so a socket that is there already was left
    /// by a service that is gone.
    ///
    /// - Parameter path: In a folder that only the owner can open.
    public init(_ path: String) throws(Failure) {
        guard let address = SocketAddress(path) else { throw .pathTooLong(path) }
        var found = stat()
        if lstat(path, &found) == 0 {
            guard found.st_mode & S_IFMT == S_IFSOCK else { throw .inTheWay(path) }
            unlink(path)
        }
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        guard file >= 0 else { throw .system(path: path, code: errno) }
        _ = fcntl(file, F_SETFD, FD_CLOEXEC)
        // The rights come before anybody can connect, because that only works after `listen`.
        guard address.use({ bind(file, $0, $1) }) == 0, chmod(path, 0o600) == 0, lstat(path, &found) == 0,
            listen(file, 128) == 0
        else {
            let code = errno
            Darwin.close(file)
            throw .system(path: path, code: code)
        }
        self.file = file
        self.path = path
        number = found.st_ino
    }

    /// Every client that connects, until `close`. Programs of other users are turned away.
    public var connections: AsyncStream<Connection> {
        AsyncStream { continuation in
            Thread.detachNewThread { [self] in
                while true {
                    let client = accept(file, nil, nil)
                    if client < 0 {
                        switch errno {
                        case EINTR, ECONNABORTED: continue
                        case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                            // The others go on, and there is room again when one of them leaves.
                            usleep(100_000)
                            continue
                        default: return continuation.finish()
                        }
                    }
                    let connection = Connection(client)
                    if connection.peer?.user == geteuid() { continuation.yield(connection) }
                }
            }
        }
    }

    /// Stops listening. Clients that are connected stay.
    public func close() {
        shutdown(file, SHUT_RDWR)
        var found = stat()
        if lstat(path, &found) == 0, found.st_ino == number { unlink(path) }
    }

    deinit { Darwin.close(file) }
}
