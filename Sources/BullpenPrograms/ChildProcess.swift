import Darwin
import Foundation

/// A program Bullpen started, in a process group of its own.
///
/// The group is what makes stopping safe: a signal goes to this program and what it started, and to nothing else. The
/// group also lets a render outlive the service.
public final class ChildProcess: @unchecked Sendable {
    public struct Setup: Sendable {
        public var command: [String]
        public var directory: String
        /// The whole environment the program gets. Nothing is added from the service's own.
        public var environment: [String: String]
        /// Where output and errors go. New lines are added at the end.
        public var log: String
        /// Opens a second pair of pipes on file descriptors 3 and 4, for a driver to talk through.
        public var hasChannel: Bool

        public init(
            command: [String], directory: String, environment: [String: String], log: String,
            hasChannel: Bool = false
        ) {
            self.command = command
            self.directory = directory
            self.environment = environment
            self.log = log
            self.hasChannel = hasChannel
        }
    }

    public enum Ending: Hashable, Sendable {
        case exited(Int32)
        case signaled(Int32)

        public var isSuccess: Bool { self == .exited(0) }
    }

    public struct LaunchFailure: Error, Hashable, Sendable {
        public var program: String
        public var code: Int32
        /// A plain sentence for a person.
        public var sentence: String {
            switch code {
            case ENOENT: "\(program) wasn't found"
            case EACCES: "\(program) can't be run. It isn't a program, or it isn't allowed"
            default: "\(program) didn't start: \(String(cString: strerror(code)))"
            }
        }
    }

    public let id: pid_t
    /// For writing to the program and reading from it. Only with `hasChannel`.
    public let channel: (write: FileHandle, read: FileHandle)?

    private let lock = NSLock()
    private var ending: Ending?
    private var isStopping = false
    private var waiting: [UUID: CheckedContinuation<Ending?, Never>] = [:]

    public init(_ setup: Setup) throws {
        let program = setup.command.first ?? ""
        let path = Self.find(program, in: setup.environment["PATH"], from: setup.directory)

        var toProgram: [Int32] = [-1, -1]
        var fromProgram: [Int32] = [-1, -1]
        if setup.hasChannel {
            guard pipe(&toProgram) == 0, pipe(&fromProgram) == 0 else {
                throw LaunchFailure(program: program, code: errno)
            }
        }
        defer {
            if setup.hasChannel {
                close(toProgram[0])
                close(fromProgram[1])
            }
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addchdir(&actions, setup.directory)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, setup.log, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        if setup.hasChannel {
            // The pipes may already sit on 3 or 4, so they move out of the way first.
            let reading = fcntl(toProgram[0], F_DUPFD_CLOEXEC, 10)
            let writing = fcntl(fromProgram[1], F_DUPFD_CLOEXEC, 10)
            defer {
                close(reading)
                close(writing)
            }
            posix_spawn_file_actions_adddup2(&actions, reading, 3)
            posix_spawn_file_actions_adddup2(&actions, writing, 4)
            id = try Self.spawn(path, setup, &actions)
        } else {
            id = try Self.spawn(path, setup, &actions)
        }

        if setup.hasChannel {
            // Writing to a program that is gone must be an error here, not a signal that ends the service.
            _ = fcntl(toProgram[1], F_SETNOSIGPIPE, 1)
            channel = (
                FileHandle(fileDescriptor: toProgram[1], closeOnDealloc: true),
                FileHandle(fileDescriptor: fromProgram[0], closeOnDealloc: true)
            )
        } else {
            channel = nil
        }
        watch()
    }

    private static func spawn(
        _ path: String, _ setup: Setup, _ actions: inout posix_spawn_file_actions_t?
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Its own group, usual signals, and no files of the service left open in it.
        let flags =
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var signals = sigset_t()
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attributes, &signals)

        var arguments = setup.command.map { strdup($0) } + [nil]
        var environment =
            setup.environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for argument in arguments { free(argument) }
            for variable in environment { free(variable) }
        }
        var id: pid_t = 0
        let result = posix_spawn(&id, path, &actions, &attributes, &arguments, &environment)
        guard result == 0 else { throw LaunchFailure(program: setup.command.first ?? "", code: result) }
        return id
    }

    /// Looks a program up the way a shell does, in the job's own `PATH`.
    static func find(_ program: String, in path: String?, from directory: String) -> String {
        if program.contains("/") {
            return program.hasPrefix("/") ? program : directory + "/" + program
        }
        for folder in (path ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":") {
            let candidate = "\(folder)/\(program)"
            if access(candidate, X_OK) == 0 { return candidate }
        }
        return program
    }

    // MARK: Ending

    /// Waits until the program is gone.
    public func end() async -> Ending {
        await wait(atMost: nil) ?? .exited(-1)
    }

    /// Waits until the program is gone, or returns `nil` when the time is up.
    public func end(within time: Duration) async -> Ending? {
        await wait(atMost: time)
    }

    public var isRunning: Bool { lock.withLock { ending == nil } }

    private func wait(atMost time: Duration?) async -> Ending? {
        await withCheckedContinuation { continuation in
            let ticket = UUID()
            let known = lock.withLock {
                if ending == nil { waiting[ticket] = continuation }
                return ending
            }
            if let known {
                continuation.resume(returning: known)
            } else if let time {
                let seconds = Double(time.components.seconds) + Double(time.components.attoseconds) / 1e18
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
                    lock.withLock { waiting.removeValue(forKey: ticket) }?.resume(returning: nil)
                }
            }
        }
    }

    private func watch() {
        Thread.detachNewThread { [self] in
            // This only looks. The program keeps its number until it is collected below, under the lock, so a signal
            // can never reach another program that got the same number.
            var info = siginfo_t()
            while waitid(P_PID, id_t(id), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
            let (ending, waiting) = lock.withLock {
                // Its leader is gone. What it started must not outlive a stop either.
                if isStopping { killpg(id, SIGKILL) }
                var status: Int32 = 0
                while waitpid(id, &status, 0) == -1 && errno == EINTR {}
                let code = status & 0x7f
                let ending = code == 0 ? Ending.exited((status >> 8) & 0xff) : .signaled(code)
                self.ending = ending
                defer { self.waiting = [:] }
                return (ending, self.waiting.values)
            }
            for continuation in waiting { continuation.resume(returning: ending) }
        }
    }

    // MARK: Stopping

    /// Sends a signal to the program and everything in its group. Does nothing once the program has ended.
    public func signal(_ signal: Int32) {
        lock.withLock {
            guard ending == nil, id > 1 else { return }
            killpg(id, signal)
        }
    }

    /// Asks politely, then less so. The caller only does this between frames, or when the frame may be lost.
    public func stop(patience: Duration = .seconds(10)) async {
        lock.withLock { isStopping = true }
        for step in [SIGINT, SIGTERM, SIGKILL] {
            signal(step)
            if await end(within: patience) != nil { return }
        }
        _ = await end()
    }
}
