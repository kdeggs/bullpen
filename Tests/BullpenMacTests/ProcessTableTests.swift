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
        #expect(table.members(ofGroup: 10).map(\.pid) == [10, 11, 12, 13])
        #expect(table.memory(ofGroup: 10) == 4321)
        #expect(table.memory(ofGroup: 12) == 4300)
    }

    @Test("Memory is unknown for an empty group, and when part of it can't be read")
    func unknownMemory() {
        let table = ProcessTable([
            process(10, group: 10), process(11, parent: 10, group: 10, footprint: nil),
        ])
        #expect(table.memory(ofGroup: 10) == nil)
        #expect(table.memory(ofGroup: 99) == nil)
    }

    @Test("Processes that name each other as parent don't loop")
    func loop() {
        let table = ProcessTable([process(10, parent: 11, group: 10), process(11, parent: 10, group: 11)])
        #expect(table.members(ofGroup: 10).map(\.pid) == [10, 11])
    }

    @Test("A reused number is a different process")
    func reusedNumber() {
        let table = ProcessTable([process(10, group: 10, startedAt: 2)])
        #expect(table[ProcessIdentity(pid: 10, startedAt: 2)] != nil)
        #expect(table[ProcessIdentity(pid: 10, startedAt: 1)] == nil)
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
        #expect(table.members(ofGroup: getpgrp()).contains(found))

        child.terminate()
        child.waitUntilExit()
        #expect(try #require(ProcessTable.now())[found.identity] == nil)
    }
}
