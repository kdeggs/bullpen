import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("Taking Bullpen off a Mac")
struct RemovalTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private var home: BullpenHome {
        BullpenHome(environment: ["BULLPEN_HOME": root.appending(path: "home").path])
    }

    private func remove() { try? FileManager.default.removeItem(at: root) }
    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: path).path)
    }
    private func write(_ path: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("content".utf8).write(to: file)
    }

    /// A queue with one job that renders into `out`, with everything a service leaves behind.
    private func leaveQueue(state: JobRecord.State = .finished, program: ProcessIdentity? = nil) throws
        -> String
    {
        let store = try Store(folder: home.folder)
        _ = try Workshop(home: home, store: store, environment: [:])
        let job = try store.add(
            JobRecord.Request(
                name: "shot", command: ["true"], directory: "/", environment: [:],
                sender: Sender(name: "Test"),
                folder: root.appending(path: "out").path, frames: nil, workload: .cpu, waitsFor: [],
                allowPauses: true),
            at: Date())
        try store.change(job.id) {
            $0.state = state
            $0.findings.program = program
        }
        for name in ["logs/job-1.log", "feedback/1.json", "service.log"] { try write("home/\(name)") }
        try write("out/0001.png")
        return "\(store.id)-job\(job.id)"
    }

    @Test("Everything Bullpen keeps goes, and rendered frames stay")
    func everything() async throws {
        defer { remove() }
        let name = try leaveQueue()
        try write("out/.bullpen/staging/\(name)-2/0002.png")
        let report = try await Removal.run(home, givingUp: false)
        #expect(report == RemovalReport())
        #expect(!exists("home") && !exists("out/.bullpen") && exists("out/0001.png"))
        // Asked again, there is nothing to do.
        #expect(try await Removal.run(home, givingUp: false) == RemovalReport())
    }

    @Test("With jobs that haven't ended, nothing goes unless somebody gives them up")
    func unfinished() async throws {
        defer { remove() }
        _ = try leaveQueue(state: .waiting)
        #expect(try await Removal.run(home, givingUp: false).unfinished == 1)
        #expect(exists("home/bullpen.sqlite") && exists("home/logs/job-1.log"))
        #expect(try await Removal.run(home, givingUp: true).unfinished == 1)
        #expect(!exists("home"))
    }

    @Test("Frames that were replaced or never moved into place stay, and the report says where")
    func keptFrames() async throws {
        defer { remove() }
        let name = try leaveQueue()
        for kept in ["replaced/0001 before/0001.png", "staging/\(name)-3/0003.png"] {
            try write("out/.bullpen/\(kept)")
        }
        try write("out/.bullpen/staging/\(name)-3/.finished")
        let report = try await Removal.run(home, givingUp: false)
        #expect(report.foldersWithFrames == [root.appending(path: "out").path])
        #expect(exists("out/.bullpen/replaced/0001 before/0001.png"))
        #expect(exists("out/.bullpen/staging/\(name)-3/0003.png"))
        #expect(!exists("home"))
    }

    @Test("What another queue is rendering into the same folder isn't touched")
    func anotherQueue() async throws {
        defer { remove() }
        _ = try leaveQueue()
        try write("out/.bullpen/staging/0123abcd-job1-7/0007.png")
        #expect(try await Removal.run(home, givingUp: true).foldersWithFrames.count == 1)
        #expect(exists("out/.bullpen/staging/0123abcd-job1-7/0007.png"))
    }

    @Test("Files from somebody else in the same folder stay")
    func otherFiles() async throws {
        defer { remove() }
        _ = try leaveQueue()
        for name in ["letter.txt", "logs/build.log", "programs/mine.py"] { try write("home/\(name)") }
        #expect(try await Removal.run(home, givingUp: false).hasOtherFiles)
        #expect(exists("home/letter.txt") && exists("home/logs/build.log") && exists("home/programs/mine.py"))
        #expect(!exists("home/bullpen.sqlite") && !exists("home/logs/job-1.log") && !exists("home/feedback"))
    }

    @Test("A program that a job left running is ended before its files go")
    func leftOver() async throws {
        defer { remove() }
        let program = Process()
        program.executableURL = URL(filePath: "/usr/bin/perl")
        // Bullpen's programs lead a group of their own.
        program.arguments = ["-e", "setpgrp(0, 0); $| = 1; print 'x'; sleep 60"]
        let output = Pipe()
        program.standardOutput = output
        try program.run()
        _ = try output.fileHandleForReading.read(upToCount: 1)
        let identity = try #require(ProcessTable.identity(of: program.processIdentifier))
        _ = try leaveQueue(state: .rendering, program: identity)
        #expect(try await Removal.run(home, givingUp: false).unfinished == 1)
        #expect(ProcessTable.identity(of: identity.pid) == identity)
        _ = try await Removal.run(home, givingUp: true)
        #expect(ProcessTable.identity(of: identity.pid) != identity)
    }

    @Test("While a service uses the queue, nothing goes")
    func inUse() async throws {
        defer { remove() }
        let store = try Store(folder: home.folder)
        await #expect(throws: (any Error).self) { try await Removal.run(home, givingUp: false) }
        await #expect(throws: (any Error).self) { try await Removal.run(home, givingUp: true) }
        #expect(exists("home/bullpen.sqlite"))
        withExtendedLifetime(store) {}
    }

    @Test("A queue that can't be read goes only if somebody says that jobs may be lost")
    func damaged() async throws {
        defer { remove() }
        try write("home/bullpen.sqlite")
        await #expect(throws: (any Error).self) { try await Removal.run(home, givingUp: false) }
        #expect(exists("home/bullpen.sqlite"))
        _ = try await Removal.run(home, givingUp: true)
        #expect(!exists("home"))
    }
}
