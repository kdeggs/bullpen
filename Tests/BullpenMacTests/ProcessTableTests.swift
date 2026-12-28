import Foundation
import Testing

@testable import BullpenMac

@Suite("Processes")
struct ProcessTableTests {
    private func process(
        _ pid: Int32, parent: Int32 = 1, group: Int32, startedAt: Int64 = 1, footprint: Int64? = 1
    ) -> RunningProcess {
        RunningProcess(
            identity: ProcessIdentity(pid: pid, startedAt: startedAt), parent: parent, group: group,
            footprint: footprint)
    }

    @Test("A group's memory includes children that left the group, and nothing else")
    func groupMemory() {
        let table = ProcessTable([
            process(10, group: 10, footprint: 1),
            process(11, parent: 10, group: 10, footprint: 20),
            // Left the group, and started one more.
            process(12, parent: 11, group: 12, footprint: 300),
            process(13, parent: 12, group: 12, footprint: 4000),
            process(20, group: 20, footprint: 50_000),
        ])
        #expect(table.members(of: 10).map(\.pid) == [10, 11, 12, 13])
        #expect(table.memory(of: 10) == 4321)
        #expect(table.memory(of: 12) == 4300)
    }

    @Test("Memory is unknown for an empty group, and when part of it can't be read")
    func unknownMemory() {
        let table = ProcessTable([
            process(10, group: 10), process(11, parent: 10, group: 10, footprint: nil),
        ])
        #expect(table.memory(of: 10) == nil)
        #expect(table.memory(of: 99) == nil)
    }

    @Test("Processes that name each other as parent don't loop")
    func loop() {
        let table = ProcessTable([process(10, parent: 11, group: 10), process(11, parent: 10, group: 11)])
        #expect(table.members(of: 10).map(\.pid) == [10, 11])
    }

    @Test("A reused number is a different process")
    func reusedNumber() {
        let table = ProcessTable([process(10, group: 10, startedAt: 2)])
        #expect(table[ProcessIdentity(pid: 10, startedAt: 2)] != nil)
        #expect(table[ProcessIdentity(pid: 10, startedAt: 1)] == nil)
    }

    @Test("A program runs as long as anything is left in its group, but not when its number is used again")
    func stillRunning() {
        let program = ProcessIdentity(pid: 10, startedAt: 1)
        #expect(ProcessTable([process(10, group: 10)]).isRunning(program))
        #expect(ProcessTable([process(11, group: 10)]).isRunning(program), "its child goes on")
        #expect(!ProcessTable([process(10, group: 10, startedAt: 2)]).isRunning(program))
        #expect(!ProcessTable([process(11, group: 11)]).isRunning(program))
        // After the Mac restarted, the same number is somebody else's.
        let old = ProcessIdentity(pid: 10, startedAt: 1, session: "before")
        #expect(!ProcessTable([process(11, group: 10)]).isRunning(old))
        #expect(!ProcessTable([process(10, group: 10)]).isRunning(old))
    }

    @Test("A program that leads no group still counts with its children")
    func notALeader() {
        let table = ProcessTable([
            process(10, group: 5, footprint: 1), process(11, parent: 10, group: 5, footprint: 20),
            process(12, parent: 5, group: 5, footprint: 300),
        ])
        #expect(table.memory(of: 10) == 21)
    }

    @Test("A single process is identified the same way as in the whole list")
    func identity() throws {
        let me = getpid()
        let table = try #require(ProcessTable.now())
        #expect(ProcessTable.identity(of: me) == table.processes.first { $0.pid == me }?.identity)
        #expect(ProcessTable.identity(of: 0x7FFF_FFF0) == nil)
        let start = try #require(ProcessTable.startOfMac())
        #expect(start < (try #require(ProcessTable.identity(of: me)).startTime))
    }

    @Test("The programs above one are the same, read one by one or from the whole list")
    func ancestors() throws {
        let me = getpid()
        let inList = try #require(ProcessTable.now()).ancestors(of: me).map(\.pid)
        let oneByOne = ProcessTable.readAncestors(of: me)
        // The list has only the programs of this user.
        #expect(!inList.isEmpty && Array(oneByOne.map(\.pid).prefix(inList.count)) == inList)
        #expect(oneByOne.first?.pid == getppid() && oneByOne.first?.executable != nil)
        #expect(ProcessTable.readAncestors(of: 0x7FFF_FFF0).isEmpty)
        // A sandbox may leave only the name.
        let parent = try #require(oneByOne.first)
        let name = try #require(ProcessTable.entry(of: parent.pid).flatMap(ProcessTable.name))
        #expect(URL(filePath: try #require(parent.executable)).lastPathComponent.hasPrefix(name))
    }

    private func block(count: UInt8, _ text: String) -> [UInt8] { [count, 0, 0, 0] + Array(text.utf8) }

    @Test("Reads the path and the arguments, with empty ones, and stops before the environment")
    func arguments() {
        #expect(
            ProcessTable.Launch(block(count: 4, "/bin/tool\0\0\0\0tool\0-o\0\0a b\0SECRET=1\0"))
                == ProcessTable.Launch(executable: "/bin/tool", arguments: ["tool", "-o", "", "a b"]))
    }

    @Test("Arguments that are cut off are unknown", arguments: ["", "/bin/tool", "/bin/tool\0tool\0-o"])
    func cutOff(text: String) {
        #expect(ProcessTable.Launch(block(count: 2, text)) == nil)
        #expect(ProcessTable.Launch([1, 0]) == nil)
    }

    @Test("Finds the running test on this Mac")
    func now() throws {
        let table = try #require(ProcessTable.now())
        let own = try #require(table.processes.first { $0.pid == getpid() })
        #expect(own.parent == getppid())
        #expect(own.group == getpgrp())
        #expect(own.arguments == CommandLine.arguments)
        #expect(own.executable?.hasPrefix("/") == true)
        #expect(own.workingDirectory == FileManager.default.currentDirectoryPath)
        #expect(try #require(own.footprint) > 0)
        #expect(own.identity.startTime < Date())
        #expect(ProcessTable.now()?[own.identity] != nil)
    }

    @Test("A process that has finished is gone, even before its parent notices")
    func finished() throws {
        var pid: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("true"), nil]
        defer { free(arguments[0]) }
        try #require(posix_spawn(&pid, "/usr/bin/true", nil, nil, &arguments, nil) == 0)
        defer { waitpid(pid, nil, 0) }
        // Waits for the end without collecting the process.
        var information = siginfo_t()
        try #require(waitid(P_PID, id_t(pid), &information, WEXITED | WNOWAIT) == 0)
        #expect(try #require(ProcessTable.now()).processes.contains { $0.pid == pid } == false)
    }

    @Test("A child in its own group is found, and is gone after it ends")
    func child() throws {
        // Foundation starts a child in a new process group.
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        defer { child.terminate() }

        let table = try #require(ProcessTable.now())
        let found = try #require(table.processes.first { $0.pid == child.processIdentifier })
        #expect(found.arguments == ["/bin/sleep", "60"])
        #expect(found.parent == getpid())
        #expect(table.members(of: getpgrp()).contains(found))

        child.terminate()
        child.waitUntilExit()
        #expect(try #require(ProcessTable.now())[found.identity] == nil)
    }
}

@Suite("Programs from before a restart", .timeLimit(.minutes(1)))
struct LeftOverProgramTests {
    /// Starts a shell script, in a group of its own or in the one of the tests.
    private func start(_ script: String, leads: Bool = true) throws -> ProcessIdentity {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // The tests may ignore or block signals, and programs inherit both.
        var signals = sigset_t()
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attributes, &signals)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | (leads ? POSIX_SPAWN_SETPGROUP : 0)))
        var arguments = ["/bin/sh", "-c", script].map { strdup($0) } + [nil]
        defer { for argument in arguments { free(argument) } }
        var pid: pid_t = 0
        #expect(posix_spawn(&pid, "/bin/sh", nil, &attributes, &arguments, nil) == 0)
        return try #require(ProcessTable.identity(of: pid))
    }

    @Test("It is ended, even if it ignores the polite ways")
    func stop() async throws {
        let program = try start("trap '' INT TERM; while true; do sleep 0.1; done")
        await LeftOverProgram.stop(program, patience: .milliseconds(300))
        #expect(ProcessTable.identity(of: program.pid) == nil)
        waitpid(program.pid, nil, 0)
    }

    @Test("What it started is ended too, also when it goes first itself")
    func stopWithChildren() async throws {
        // In a script, a program in the background ignores SIGINT.
        let program = try start("sleep 30 & wait")
        for _ in 0..<200 where !ProcessGroup.hasOthers(than: program.pid) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ProcessGroup.hasOthers(than: program.pid))
        // It has to get ready before it ignores anything.
        try await Task.sleep(for: .milliseconds(200))
        await LeftOverProgram.stop(program, patience: .milliseconds(500))
        #expect(!ProcessGroup.hasOthers(than: program.pid))
        #expect(ProcessTable.identity(of: program.pid) == nil)
        waitpid(program.pid, nil, 0)
    }

    @Test("A group that got the number of a program from before the Mac restarted gets no signal")
    func afterRestartOfMac() async throws {
        let program = try start("sleep 30 & exec sleep 0.1")
        waitpid(program.pid, nil, 0)
        #expect(ProcessGroup.hasOthers(than: program.pid))
        var old = program
        old.session = "before"
        await LeftOverProgram.stop(old, patience: .milliseconds(200))
        #expect(ProcessGroup.hasOthers(than: program.pid))
        // This one is from the tests themselves.
        await LeftOverProgram.stop(program, patience: .milliseconds(200))
        #expect(!ProcessGroup.hasOthers(than: program.pid))
    }

    @Test("A program with the same number that isn't the one, or that leads no group, gets no signal")
    func others() async throws {
        let program = try start("exec sleep 20")
        let other = try start("exec sleep 20", leads: false)
        defer {
            for one in [program, other] {
                kill(one.pid, SIGKILL)
                waitpid(one.pid, nil, 0)
            }
        }
        await LeftOverProgram.stop(ProcessIdentity(pid: program.pid, startedAt: 1), patience: .zero)
        await LeftOverProgram.stop(other, patience: .zero)
        try await Task.sleep(for: .milliseconds(200))
        #expect(ProcessTable.identity(of: program.pid) == program)
        #expect(ProcessTable.identity(of: other.pid) == other)
    }
}
