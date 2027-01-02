import Darwin
import Foundation

/// One run of one program. macOS reuses process numbers, so the number alone could mean a different program later, above
/// all after the Mac restarted.
public struct ProcessIdentity: Hashable, Sendable, Codable {
    public var pid: Int32
    /// Microseconds since 1970. A whole number, so it survives being stored and compared.
    public var startedAt: Int64
    /// Identifies the time from one start of the Mac to the next.
    public var session: String

    public init(pid: Int32, startedAt: Int64, session: String = Self.thisSession) {
        self.pid = pid
        self.startedAt = startedAt
        self.session = session
    }

    /// The time since the Mac started last. It stays the same when somebody changes the clock.
    public static let thisSession: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var text = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &text, &size, nil, 0) == 0 else { return "" }
        return String(decoding: text.prefix { $0 != 0 }, as: UTF8.self)
    }()

    public var startTime: Date { Date(timeIntervalSince1970: Double(startedAt) / 1_000_000) }
}

/// What is known about a process. Anything macOS didn't tell is nil.
public struct RunningProcess: Hashable, Sendable {
    public var identity: ProcessIdentity
    public var parent: Int32
    public var group: Int32
    public var executable: String?
    /// Starts with the name the program was called by.
    public var arguments: [String]?
    public var workingDirectory: String?
    /// Bytes, as "Memory" in Activity Monitor counts them, including compressed memory.
    public var footprint: Int64?
    /// How long it has kept cores busy since it started, in nanoseconds.
    public var cpuTime: Int64?

    public var pid: Int32 { identity.pid }

    public init(
        identity: ProcessIdentity, parent: Int32, group: Int32, executable: String? = nil,
        arguments: [String]? = nil, workingDirectory: String? = nil, footprint: Int64? = nil,
        cpuTime: Int64? = nil
    ) {
        self.identity = identity
        self.parent = parent
        self.group = group
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.footprint = footprint
        self.cpuTime = cpuTime
    }
}

/// The processes of one user at one moment.
public struct ProcessTable: Sendable {
    public let processes: [RunningProcess]
    private let byPID: [Int32: RunningProcess]
    private let byParent: [Int32: [RunningProcess]]

    public init(_ processes: [RunningProcess]) {
        self.processes = processes
        byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { $1 })
        byParent = Dictionary(grouping: processes, by: \.parent)
    }

    /// Nil if that run has ended, even if its number is in use again.
    public subscript(identity: ProcessIdentity) -> RunningProcess? {
        guard let process = byPID[identity.pid], process.identity == identity else { return nil }
        return process
    }

    /// Whether the program is still there, or, if it led a group, anything it left behind in that group.
    ///
    /// Until the Mac restarts, macOS doesn't give a number to a new process while a group still has it. So what is left in
    /// the group belongs to this program.
    public func isRunning(_ program: ProcessIdentity) -> Bool {
        if let process = byPID[program.pid] { return process.identity == program }
        return program.session == ProcessIdentity.thisSession
            && processes.contains { $0.group == program.pid }
    }

    /// The process with this number, its group if it leads one, and everything they started, in whatever group that is
    /// now.
    ///
    /// A process that left the group and whose parent has quit belongs to launchd, and can't be traced back.
    public func members(of leader: Int32) -> [RunningProcess] {
        withDescendants(processes.filter { $0.group == leader || $0.pid == leader })
    }

    /// The process with this number, and everything it and its children started.
    public func descendants(of pid: Int32) -> [RunningProcess] {
        withDescendants(byPID[pid].map { [$0] } ?? [])
    }

    /// The programs this one runs in, nearest first.
    public func ancestors(of pid: Int32) -> [ProcessIdentity] {
        var found: [ProcessIdentity] = []
        var next = byPID[pid]?.parent
        while let parent = next.flatMap({ byPID[$0] }), !found.contains(parent.identity) {
            found.append(parent.identity)
            next = parent.parent
        }
        return found
    }

    private func withDescendants(_ start: [RunningProcess]) -> [RunningProcess] {
        var found = start
        var seen = Set(found.map(\.pid))
        var next = 0
        while next < found.count {
            for child in byParent[found[next].pid] ?? [] where seen.insert(child.pid).inserted {
                found.append(child)
            }
            next += 1
        }
        return found
    }

    /// Nil if none of them is there, or if one can't be read, because the sum would be too low.
    public func memory(of leader: Int32) -> Int64? {
        let members = members(of: leader)
        guard !members.isEmpty else { return nil }
        var sum: Int64 = 0
        for member in members {
            guard let footprint = member.footprint else { return nil }
            sum += footprint
        }
        return sum
    }
}

// MARK: - Reading

extension ProcessTable {
    /// The current user's processes. Ones that have exited or exit during the read are left out.
    ///
    /// Nil if macOS doesn't give the list.
    public static func now() -> ProcessTable? {
        guard let list = list() else { return nil }
        // One buffer for every process, because arguments can take up to a megabyte.
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: argumentLimit(), alignment: 16)
        defer { buffer.deallocate() }
        return ProcessTable(list.compactMap { read($0, buffer: buffer) })
    }

    /// Only who runs and who started whom, which takes a small part of the time that `now()` does.
    static func family() -> ProcessTable? {
        list().map { list in
            ProcessTable(
                list.filter { Int32($0.kp_proc.p_stat) != SZOMB }.map {
                    RunningProcess(
                        identity: identity($0), parent: $0.kp_eproc.e_ppid, group: $0.kp_eproc.e_pgid)
                })
        }
    }

    /// Which run of a program has this number right now. Nil if there is none, or if it has exited.
    public static func identity(of pid: Int32) -> ProcessIdentity? { entry(of: pid).map(identity) }

    /// The programs that one runs in, nearest first, read one by one. A sandbox that refuses the whole list can still
    /// allow this. If it hides where a program is, `executable` is only its name.
    public static func readAncestors(of pid: Int32) -> [RunningProcess] {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: argumentLimit(), alignment: 16)
        defer { buffer.deallocate() }
        var found: [RunningProcess] = []
        var next = entry(of: pid)?.kp_eproc.e_ppid ?? 0
        while next > 0, !found.contains(where: { $0.pid == next }), let entry = entry(of: next),
            var program = read(entry, buffer: buffer)
        {
            program.executable = program.executable ?? name(entry)
            found.append(program)
            next = program.parent
        }
        return found
    }

    /// The name macOS keeps in its list, cut off after 16 characters.
    static func name(_ entry: kinfo_proc) -> String? {
        let name = withUnsafeBytes(of: entry.kp_proc.p_comm) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return name.isEmpty ? nil : name
    }

    static func entry(of pid: Int32) -> kinfo_proc? {
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid,
            Int32(info.kp_proc.p_stat) != SZOMB
        else { return nil }
        return info
    }

    private static func identity(_ info: kinfo_proc) -> ProcessIdentity {
        let start = info.kp_proc.p_un.__p_starttime
        return ProcessIdentity(
            pid: info.kp_proc.p_pid, startedAt: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec))
    }

    /// When the Mac started.
    public static func startOfMac() -> Date? {
        var name = [CTL_KERN, KERN_BOOTTIME]
        var time = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctl(&name, 2, &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000)
    }

    private static func list() -> [kinfo_proc]? {
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: geteuid())]
        let stride = MemoryLayout<kinfo_proc>.stride
        // The list can grow between asking for its size and reading it.
        for _ in 0..<5 {
            var size = 0
            guard sysctl(&name, 4, nil, &size, nil, 0) == 0 else { return nil }
            var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
            size = list.count * stride
            if sysctl(&name, 4, &list, &size, nil, 0) == 0 {
                return Array(list.prefix(size / stride))
            }
            guard errno == ENOMEM else { return nil }
        }
        return nil
    }

    private static func read(_ info: kinfo_proc, buffer: UnsafeMutableRawBufferPointer) -> RunningProcess? {
        // A zombie has finished and only waits for its parent to notice.
        guard Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
        let pid = info.kp_proc.p_pid
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        if result != 0, errno == ESRCH { return nil }

        let launch = launch(of: pid, buffer: buffer)
        return RunningProcess(
            identity: identity(info),
            parent: info.kp_eproc.e_ppid,
            group: info.kp_eproc.e_pgid,
            executable: path(of: pid, buffer: buffer) ?? launch?.executable,
            arguments: launch?.arguments,
            workingDirectory: workingDirectory(of: pid),
            footprint: result == 0 ? Int64(clamping: usage.ri_phys_footprint) : nil,
            cpuTime: result == 0 ? nanoseconds(usage.ri_user_time &+ usage.ri_system_time) : nil)
    }

    /// macOS counts the time of a process in ticks, and how long one takes depends on the Mac.
    private static func nanoseconds(_ ticks: UInt64) -> Int64 {
        Int64(clamping: UInt64(Double(ticks) * nanosecondsPerTick))
    }
    private static let nanosecondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        guard mach_timebase_info(&base) == KERN_SUCCESS, base.denom > 0 else { return 1 }
        return Double(base.numer) / Double(base.denom)
    }()

    private static func argumentLimit() -> Int {
        var limit: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.argmax", &limit, &size, nil, 0) == 0, limit > 0 else { return 1 << 20 }
        return Int(limit)
    }

    private static func launch(of pid: Int32, buffer: UnsafeMutableRawBufferPointer) -> Launch? {
        var name = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        guard sysctl(&name, 3, buffer.baseAddress, &size, nil, 0) == 0 else { return nil }
        return Launch(UnsafeRawBufferPointer(rebasing: buffer[..<size]))
    }

    private static func path(of pid: Int32, buffer: UnsafeMutableRawBufferPointer) -> String? {
        // libproc refuses a larger buffer than four paths.
        let length = proc_pidpath(pid, buffer.baseAddress, UInt32(min(buffer.count, 4 * Int(MAXPATHLEN))))
        guard length > 0 else { return nil }
        return String(decoding: buffer[..<Int(length)], as: UTF8.self)
    }

    private static func workingDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    /// How a program was started, from the block of memory macOS keeps about it.
    struct Launch: Equatable {
        var executable: String
        var arguments: [String]

        init(executable: String, arguments: [String]) {
            self.executable = executable
            self.arguments = arguments
        }

        /// The block is the number of arguments, the program's path, padding, the arguments and then the environment.
        /// The environment can hold passwords, so nothing after the last argument is read.
        init?(_ block: some Collection<UInt8>) {
            let head = block.prefix(4)
            guard head.count == 4 else { return nil }
            var count = head.reversed().reduce(0) { $0 << 8 | Int($1) }
            var rest = block.dropFirst(4)

            func next() -> String? {
                guard let end = rest.firstIndex(of: 0) else { return nil }
                defer { rest = rest[rest.index(after: end)...] }
                return String(decoding: rest[..<end], as: UTF8.self)
            }
            guard let path = next() else { return nil }
            rest = rest.drop { $0 == 0 }
            var arguments: [String] = []
            while count > 0 {
                guard let argument = next() else { return nil }
                arguments.append(argument)
                count -= 1
            }
            self.init(executable: path, arguments: arguments)
        }
    }
}
