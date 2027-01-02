import BullpenMac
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
        /// Whether it only counts as ended once everything it started has ended too. Otherwise that is ended with it.
        public var waitsForChildren = false
        /// How long its folder and its log may take to open.
        public var patience: Duration = .seconds(30)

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
        public enum Part: Hashable, Sendable {
            case program
            /// The folder the program should work in.
            case folder(String)
            case log(String)
            /// One of the two didn't answer.
            case access
        }
        public var program: String
        public var part = Part.program
        public var code: Int32

        /// Whether it may work later without a change to the job, such as when a drive is back.
        public var mayPass: Bool {
            part != .program || [EAGAIN, ENOMEM, EMFILE, ENFILE].contains(code)
        }
        /// A plain sentence for a person.
        public var sentence: String {
            let reason = String(cString: strerror(code))
            return switch (part, code) {
            case (.folder(let path), ENOENT): "The folder \(path) isn't there"
            case (.folder(let path), _): "The folder \(path) can't be opened: \(reason)"
            case (.log(let path), _): "The log \(path) can't be written: \(reason)"
            case (.access, _):
                "\(program) can't start yet. macOS may be waiting for someone to allow access to its folder"
            case (.program, ENOENT): "\(program) wasn't found"
            case (.program, EACCES): "\(program) can't be run. It isn't a program, or it isn't allowed"
            case (.program, _): "\(program) didn't start: \(reason)"
            }
        }
    }

    /// Called with the number of a program that exists and hasn't run anything yet. It runs once this returns. If this
    /// throws, it never does.
    public typealias WillRun = @Sendable (pid_t) throws -> Void

    public let id: pid_t
    /// For writing to the program and reading from it. Only with `hasChannel`.
    public let channel: (write: FileHandle, read: FileHandle)?

    private let waitsForChildren: Bool
    private let lock = NSLock()
    private var ending: Ending?
    private var isStopping = false
    private var waiting: [UUID: CheckedContinuation<Ending?, Never>] = [:]

    /// Starts a program without waiting forever for its folder or its log. A start that takes too long is given up, and
    /// that program never runs. Cutting `wait` short does the same at once.
    package static func launch(
        _ setup: Setup, wait: DriveWork.Wait, willRun: @escaping WillRun
    ) async throws -> ChildProcess {
        let place = "Start in \(setup.directory) with \(setup.log)"
        let result = await DriveWork.shared.run(in: place, patience: setup.patience, wait: wait) { commit in
            try ChildProcess(setup) { id in
                try commit()
                try willRun(id)
            }
        }
        guard let result else {
            throw LaunchFailure(program: setup.command.first ?? "", part: .access, code: ETIMEDOUT)
        }
        return try result.get()
    }

    /// Waits as long as the folder and the log take to open. `launch` doesn't.
    init(_ setup: Setup, willRun: WillRun = { _ in }) throws {
        waitsForChildren = setup.waitsForChildren
        let program = setup.command.first ?? ""
        let path = Self.find(program, in: setup.environment["PATH"], from: setup.directory)

        // Closed at the end, whatever happens. The program has its own copies by then.
        var opened: [Int32] = []
        defer { for file in opened { close(file) } }
        /// Out of the way of the numbers the program gets, and never passed on by accident.
        func keep(_ file: Int32, for part: LaunchFailure.Part = .program) throws -> Int32 {
            guard file >= 0 else { throw LaunchFailure(program: program, part: part, code: errno) }
            defer { close(file) }
            let high = fcntl(file, F_DUPFD_CLOEXEC, 10)
            guard high >= 0 else { throw LaunchFailure(program: program, part: part, code: errno) }
            opened.append(high)
            return high
        }

        let folder = open(setup.directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        _ = try keep(folder, for: .folder(setup.directory))
        let log = try keep(
            open(setup.log, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644), for: .log(setup.log))

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addchdir(&actions, setup.directory)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, log, 1)
        posix_spawn_file_actions_adddup2(&actions, log, 2)

        var ours: (write: FileHandle, read: FileHandle)?
        if setup.hasChannel {
            func ends() throws -> (read: Int32, write: Int32) {
                var pair: [Int32] = [-1, -1]
                guard pipe(&pair) == 0 else { throw LaunchFailure(program: program, code: errno) }
                return (pair[0], pair[1])
            }
            let toProgram = try ends()
            let writing = FileHandle(fileDescriptor: toProgram.write, closeOnDealloc: true)
            let itsReading = try keep(toProgram.read)
            let fromProgram = try ends()
            let reading = FileHandle(fileDescriptor: fromProgram.read, closeOnDealloc: true)
            let itsWriting = try keep(fromProgram.write)
            for file in [toProgram.write, fromProgram.read] { _ = fcntl(file, F_SETFD, FD_CLOEXEC) }
            // Writing to a program that is gone must be an error here, not a signal that ends the service.
            _ = fcntl(toProgram.write, F_SETNOSIGPIPE, 1)
            posix_spawn_file_actions_adddup2(&actions, itsReading, 3)
            posix_spawn_file_actions_adddup2(&actions, itsWriting, 4)
            ours = (writing, reading)
        }

        id = try Self.spawn(path, setup, &actions)
        channel = ours
        do {
            try willRun(id)
        } catch {
            // It never ran, so there is nothing to ask politely.
            kill(id, SIGKILL)
            var status: Int32 = 0
            while waitpid(id, &status, 0) == -1 && errno == EINTR {}
            throw error
        }
        kill(id, SIGCONT)
        watch()
    }

    private static func spawn(
        _ path: String, _ setup: Setup, _ actions: inout posix_spawn_file_actions_t?
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Its own group, usual signals, no files of the service left open in it, and not running yet.
        let flags =
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_START_SUSPENDED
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

    /// Why a program can't start the way things are now.
    package enum Obstacle: Hashable, Sendable {
        /// Nothing has the path.
        case missing(String)
        /// It is a name alone, and neither the folders of this `PATH` nor the folder it starts in have it.
        case notFound(path: String)
        case folder(String)
        case notExecutable(String)
        case closed(String, code: Int32)
    }

    /// Looks for a program in the same places as a start does, without running anything. It may wait for a drive.
    package static func obstacle(to program: String, in path: String?, from directory: String) -> Obstacle? {
        let found = find(program, in: path, from: directory)
        // The program starts in its folder, so macOS looks there for whatever is still relative.
        let whole = found.hasPrefix("/") ? found : directory + "/" + found
        let clean = URL(filePath: whole).standardized.path(percentEncoded: false)
        var facts = stat()
        guard stat(whole, &facts) == 0 else {
            let code = errno
            guard [ENOENT, ENOTDIR].contains(code) else { return .closed(clean, code: code) }
            return program.contains("/") ? .missing(clean) : .notFound(path: path ?? usualPath)
        }
        if facts.st_mode & S_IFMT == S_IFDIR { return .folder(clean) }
        return access(whole, X_OK) == 0 ? nil : .notExecutable(clean)
    }

    private static let usualPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// Looks a program up the way a shell does, in the job's own `PATH`.
    static func find(_ program: String, in path: String?, from directory: String) -> String {
        if program.contains("/") {
            return program.hasPrefix("/") ? program : directory + "/" + program
        }
        for folder in (path ?? usualPath).split(separator: ":") {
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
            // Its leader is gone. What it started must not go on beside the next try or the next job.
            let isSuccess = info.si_code == CLD_EXITED && info.si_status == 0
            while ProcessGroup.hasOthers(than: id) {
                if !waitsForChildren || !isSuccess || lock.withLock({ isStopping }) { killpg(id, SIGKILL) }
                usleep(50_000)
            }
            let (ending, waiting) = lock.withLock {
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
