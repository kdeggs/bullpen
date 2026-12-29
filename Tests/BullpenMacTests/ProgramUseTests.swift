import Foundation
import Testing

@testable import BullpenMac

@Suite("How much each program uses")
struct ProgramUseTests {
    private func process(
        _ pid: Int32, _ path: String, parent: Int32 = 1, started: Int64 = 1, cpu: Double = 0,
        memory: Int64 = 0
    ) -> RunningProcess {
        RunningProcess(
            identity: .init(pid: pid, startedAt: started), parent: parent, group: pid, executable: path,
            footprint: memory << 30, cpuTime: Int64(cpu * 1e9))
    }

    @Test("Helpers count toward their app, and everything a job started counts toward the job")
    func groups() {
        let before = ProcessTable([
            process(10, "/Applications/Editor.app/Contents/MacOS/Editor", cpu: 5),
            process(20, "/Applications/Blender.app/Contents/MacOS/Blender", cpu: 100),
            process(30, "/bin/zsh", cpu: 1),
        ])
        let now = ProcessTable([
            process(10, "/Applications/Editor.app/Contents/MacOS/Editor", cpu: 5.5, memory: 1),
            process(
                11, "/Applications/Editor.app/Contents/Helpers/Page.app/Contents/MacOS/Page", parent: 10,
                cpu: 0.5, memory: 1),
            process(20, "/Applications/Blender.app/Contents/MacOS/Blender", cpu: 104, memory: 9),
            process(21, "/usr/bin/python3", parent: 20, cpu: 1, memory: 1),
            // The number was used by another program before.
            process(30, "/bin/bash", started: 2, cpu: 3),
        ])
        let blender = ProcessIdentity(pid: 20, startedAt: 1)
        let found = ProgramUse.list(in: now, before: (before, 2), owned: [(blender, "Opening shot", 7)])
        #expect(found.map(\.name) == ["Opening shot", "bash", "Editor"])
        #expect(found.map(\.owner) == [7, nil, nil] && found.map(\.processes) == [2, 1, 2])
        #expect(found.map(\.cpuPercent) == [250, 150, 50])
        #expect(found.map(\.memory) == [10 << 30, 0, 2 << 30])
        #expect(found.map(\.app) == ["/Applications/Blender.app", nil, "/Applications/Editor.app"])
        #expect(ProgramUse.list(in: now, before: nil).allSatisfy { $0.cpuPercent == nil })
    }

    @Test("The CPU time of a process is in real seconds")
    func realTime() throws {
        func used() throws -> Double {
            let table = try #require(ProcessTable.now())
            let me = try #require(table.processes.first { $0.pid == getpid() })
            return Double(try #require(me.cpuTime)) / 1e9
        }
        func clock() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e9 }
        while clock() < 0.3 {}
        // Other tests use the same process meanwhile, so only the time between these two is certain.
        let (before, read, after) = (clock(), try used(), clock())
        #expect(read > before - 0.05 && read < after + 0.05)
    }
}
