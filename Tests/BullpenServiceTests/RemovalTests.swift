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

    private func clean() { try? FileManager.default.removeItem(at: root) }
    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: path).path)
    }
    private func write(_ path: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("content".utf8).write(to: file)
    }

    private func remove(
        givingUp: Bool = false, as sender: Sender = Sender(name: "Test", project: "/one"),
        looking: Bool = false, installed: Bool = false
    ) async throws -> RemovalReport {
        try await Removal.run(
            home,
            RemovalAsk(sender: sender, givesUpJobs: givingUp, expectsQueue: installed, onlyLooks: looking),
            queuePatience: .milliseconds(100))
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
                sender: Sender(name: "Test", project: "/one"),
                folder: root.appending(path: "out").path, frames: nil, workload: .cpu, waitsFor: [],
                allowPauses: true),
            at: Date())
        try store.change(job.id) {
            $0.state = state
            $0.startedAt = Date()
            $0.findings.program = program
        }
        for name in [
            "logs/job-1.log", "feedback/1.json", "looks/0a1b_-2.5.png", "looks/tmp8_x.png",
            "images/job-1-1.jpg", "images/job-1-2.png",
            "updates/look.json", "updates/progress.json", "updates/lock", "updates/decision",
            "updates/download-1/Bullpen.app/x",
            "service.log", "whole-files.json",
        ] { try write("home/\(name)") }
        try write("out/0001.png")
        return "\(store.id)-job\(job.id)"
    }

    @Test("Everything Bullpen keeps goes, and rendered frames stay")
    func everything() async throws {
        defer { clean() }
        let name = try leaveQueue()
        try write("out/.bullpen/staging/\(name)-2/0002.png")
        let report = try await remove()
        #expect(report.problem == nil && report.foldersWithFrames.isEmpty && report.foldersNotReached.isEmpty)
        #expect(!exists("home") && !exists("out/.bullpen") && exists("out/0001.png"))
        // Asked again, there is nothing to do.
        #expect(try await remove() == RemovalReport())
    }

    @Test("With jobs that haven't ended, nothing goes unless somebody gives them up")
    func unfinished() async throws {
        defer { clean() }
        _ = try leaveQueue(state: .waiting)
        let refused = try #require(try await remove().problem)
        #expect(refused.message.hasPrefix("1 job hasn't ended, so nothing was removed."))
        // Somebody else's job isn't theirs to give up, also if it is the same agent in another project.
        for other in [Sender(name: "Agent", project: "/one"), Sender(name: "Test", project: "/two")] {
            #expect(try await remove(givingUp: true, as: other).problem?.code == .needsApproval)
        }
        #expect(exists("home/bullpen.sqlite") && exists("home/logs/job-1.log"))
        let owner = Sender(name: "You", isPerson: true)
        #expect(try await remove(givingUp: true, as: owner, looking: true).problem == nil)
        #expect(exists("home/bullpen.sqlite"), "it only looked")
        #expect(try await remove(givingUp: true).problem == nil)
        #expect(!exists("home"))
    }

    @Test("Frames that were replaced or never moved into place stay, and the report says where")
    func keptFrames() async throws {
        defer { clean() }
        let name = try leaveQueue()
        for kept in ["replaced/0001 before/0001.png", "staging/\(name)-3/0003.png"] {
            try write("out/.bullpen/\(kept)")
        }
        try write("out/.bullpen/staging/\(name)-3/.finished")
        let report = try await remove()
        #expect(report.foldersWithFrames == [root.appending(path: "out").path])
        #expect(exists("out/.bullpen/replaced/0001 before/0001.png"))
        #expect(exists("out/.bullpen/staging/\(name)-3/0003.png"))
        #expect(!exists("home"))
    }

    @Test("What another queue is rendering into the same folder isn't touched")
    func anotherQueue() async throws {
        defer { clean() }
        _ = try leaveQueue()
        try write("out/.bullpen/staging/0123abcd-job1-7/0007.png")
        #expect(try await remove(givingUp: true).foldersWithFrames.count == 1)
        #expect(exists("out/.bullpen/staging/0123abcd-job1-7/0007.png"))
    }

    @Test("Files from somebody else in the same folder stay")
    func otherFiles() async throws {
        defer { clean() }
        _ = try leaveQueue()
        for name in ["letter.txt", "logs/build.log", "programs/mine.py"] {
            try write("home/\(name)")
        }
        #expect(try await remove().hasOtherFiles)
        #expect(exists("home/letter.txt") && exists("home/logs/build.log") && exists("home/programs/mine.py"))
        #expect(!exists("home/bullpen.sqlite") && !exists("home/logs/job-1.log") && !exists("home/feedback"))
    }

    @Test("Only copies of images go, not a folder named like one or what a link leads to")
    func images() async throws {
        defer { clean() }
        _ = try leaveQueue()
        try write("home/images/job-1-3.png/mine.txt")
        try write("letter.txt")
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "home/images/job-1-4.png"),
            withDestinationURL: root.appending(path: "letter.txt"))
        #expect(try await remove().hasOtherFiles)
        #expect(!exists("home/images/job-1-1.jpg") && !exists("home/images/job-1-2.png"))
        #expect(exists("home/images/job-1-3.png/mine.txt") && exists("home/images/job-1-4.png"))

        clean()
        _ = try leaveQueue()
        try FileManager.default.moveItem(
            at: root.appending(path: "home/images"), to: root.appending(path: "elsewhere"))
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "home/images"), withDestinationURL: root.appending(path: "elsewhere"))
        #expect(try await remove().hasOtherFiles)
        #expect(exists("elsewhere/job-1-1.jpg") && exists("home/images/job-1-2.png"))
    }

    @Test("Plug-ins go with everything in them, and other folders beside them stay")
    func plugins() async throws {
        defer { clean() }
        _ = try leaveQueue()
        for name in ["Sample/plugin.json", "Sample/lib/draw.py", ".passing-1/half"] {
            try write("home/plugins/\(name)")
        }
        #expect(try await remove().hasOtherFiles == false)
        #expect(!exists("home"))
        _ = try leaveQueue()
        for name in ["Sample/plugin.json", "mine/letter.txt"] { try write("home/plugins/\(name)") }
        #expect(try await remove().hasOtherFiles)
        #expect(!exists("home/plugins/Sample") && exists("home/plugins/mine/letter.txt"))
    }

    @Test("A program that a job left running is ended before its files go")
    func leftOver() async throws {
        defer { clean() }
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
        #expect(try await remove().problem != nil)
        #expect(ProcessTable.identity(of: identity.pid) == identity)
        _ = try await remove(givingUp: true)
        #expect(ProcessTable.identity(of: identity.pid) != identity)
    }

    @Test("While a service uses the queue, nothing goes")
    func inUse() async throws {
        defer { clean() }
        let store = try Store(folder: home.folder)
        await #expect(throws: Store.InUse.self) { try await remove() }
        await #expect(throws: Store.InUse.self) { try await remove(givingUp: true) }
        #expect(try await remove(looking: true).hasQueue, "looking is always possible")
        #expect(exists("home/bullpen.sqlite"))
        withExtendedLifetime(store) {}
    }

    @Test("A queue that can't be read goes only if the owner says that jobs may be lost")
    func damaged() async throws {
        defer { clean() }
        try write("home/bullpen.sqlite")
        #expect(try await remove().problem?.code == .notPossibleNow)
        #expect(try await remove(givingUp: true).problem?.code == .needsApproval)
        #expect(exists("home/bullpen.sqlite"))
        let report = try await remove(givingUp: true, as: Sender(name: "You", isPerson: true))
        #expect(report.isQueueUnreadable && report.problem == nil)
        #expect(!exists("home"))
    }

    @Test("A frame that was read back but found something in its way stays")
    func unplaced() async throws {
        defer { clean() }
        let name = try leaveQueue()
        try write("out/.bullpen/staging/\(name)-2/0002.png")
        try Store(folder: home.folder).record(
            FrameRecord(
                job: JobID(1), frame: 2, state: .placing, files: ["0002.png"], attempts: 1, at: Date()))
        #expect(try await remove().foldersWithFrames == [root.appending(path: "out").path])
        #expect(exists("out/.bullpen/staging/\(name)-2/0002.png"))
    }

    @Test("A queue that is hidden or missing isn't taken for none, if there should be one")
    func hiddenQueue() async throws {
        defer {
            chmod(home.path, 0o700)
            clean()
        }
        _ = try leaveQueue(state: .waiting)
        chmod(home.path, 0)
        for owner in [Sender(name: "Test", project: "/one"), Sender(name: "You", isPerson: true)] {
            let problem = try #require(try await remove(givingUp: true, as: owner, looking: true).problem)
            #expect(problem.message == "The queue can't be opened: Permission denied. Nothing was removed")
        }
        chmod(home.path, 0o700)
        try FileManager.default.removeItem(at: home.folder)
        #expect(try await remove().problem == nil)
        #expect(try await remove(installed: true).problem?.message.contains("isn't in \(home.path)") == true)
    }

    @Test("Without a queue in it, a folder is somebody else's")
    func noQueue() async throws {
        defer { clean() }
        let names = [
            "lock/thesis.txt", "service.log/deep", "logs/job-7.log", "feedback/12.json", "service/main.go",
        ]
        for name in names { try write("home/\(name)") }
        #expect(try await remove(givingUp: true).hasOtherFiles)
        #expect(names.allSatisfy { exists("home/\($0)") })
    }

    @Test("What an install that never got to a queue left goes too")
    func onlyAService() async throws {
        defer { clean() }
        for name in ["service/program/bullpend", "service/program/macmon", "service.log"] {
            try write("home/\(name)")
        }
        #expect(try await remove().problem == nil)
        #expect(!exists("home"))
    }

    @Test("Folders that have moved are named, and so are the ones from before the scene changed its output")
    func movedFolders() async throws {
        defer { clean() }
        let name = try leaveQueue()
        let gone = root.appending(path: "gone").path
        let earlier = root.appending(path: "earlier").path
        try write("earlier/.bullpen/staging/\(name)-1/half.png")
        try Store(folder: home.folder).change(JobID(1)) { $0.findings.earlierFolders = [gone, earlier] }
        let never = root.appending(path: "never").path
        let waiting = try Store(folder: home.folder).add(
            JobRecord.Request(
                name: "later", command: ["true"], directory: "/", environment: [:],
                sender: Sender(name: "Test", project: "/one"), folder: never, workload: .cpu, waitsFor: [],
                allowPauses: true),
            at: Date())
        #expect(waiting.startedAt == nil)
        #expect(
            try await remove(givingUp: true).foldersNotReached == [gone], "nothing was ever in the other one")
        #expect(!exists("earlier/.bullpen"))
    }
}
