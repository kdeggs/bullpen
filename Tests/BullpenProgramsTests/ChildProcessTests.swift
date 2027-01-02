import Darwin
import Foundation
import Testing

@testable import BullpenPrograms

@Suite("Starting and stopping programs", .timeLimit(.minutes(1)))
struct ChildProcessTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func start(
        _ script: String, environment: [String: String] = ["PATH": "/usr/bin:/bin"], hasChannel: Bool = false
    ) throws -> ChildProcess {
        try ChildProcess(
            .init(
                command: ["/bin/sh", "-c", script], directory: folder.path, environment: environment,
                log: folder.appending(path: "render.log").path, hasChannel: hasChannel))
    }

    private func log() throws -> String {
        try String(contentsOf: folder.appending(path: "render.log"), encoding: .utf8)
    }

    private func waitForLog(_ text: String) async throws {
        for _ in 0..<500 where (try? log().contains(text)) != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try log().contains(text))
    }

    private func isAlive(_ id: pid_t) -> Bool { kill(id, 0) == 0 }

    @Test("Output, errors and the way it ended are kept")
    func output() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try await start("echo one; echo two >&2; exit 3").end() == .exited(3))
        #expect(try await start("kill -TERM $$").end() == .signaled(SIGTERM))
        // A second program adds to the log.
        #expect(try await start("echo three").end().isSuccess)
        #expect(try log() == "one\ntwo\nthree\n")
    }

    @Test("It gets the job's folder and variables, and none of the service's own")
    func surroundings() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        setenv("BULLPEN_TEST_SECRET", "service", 1)
        _ = try await start("pwd -P; echo \"$SCENE|$BULLPEN_TEST_SECRET|\"", environment: ["SCENE": "night"])
            .end()
        let lines = try log().split(separator: "\n")
        #expect(lines.first?.hasSuffix(folder.lastPathComponent) == true)
        #expect(lines.last == "night||")
    }

    @Test("It leads a group of its own, apart from the service")
    func ownGroup() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = try start("sleep 30")
        #expect(getpgid(program.id) == program.id)
        #expect(getpgid(program.id) != getpgrp())
        await program.stop(patience: .seconds(2))
    }

    @Test("A driver can talk both ways, apart from normal output")
    func channel() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = try start("echo noise; read line <&3; echo \"got $line\" >&4", hasChannel: true)
        let channel = try #require(program.channel)
        try channel.write.write(contentsOf: Data("hello\n".utf8))
        #expect(await program.end().isSuccess)
        #expect(try channel.read.readToEnd() == Data("got hello\n".utf8))
        #expect(try log() == "noise\n")
        // Writing to a program that is gone is an error, and doesn't end the service.
        #expect(throws: (any Error).self) { try channel.write.write(contentsOf: Data("late\n".utf8)) }
    }

    @Test("Stopping ends a program that ignores the polite ways, and what it started")
    func stubborn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = try start(
            "trap '' INT TERM; sleep 60 & echo child $!; echo ready; while :; do sleep 1; done")
        try await waitForLog("ready")
        let child = try #require(
            try log().split(separator: "\n").first { $0.hasPrefix("child ") }.flatMap {
                pid_t($0.dropFirst(6))
            })
        #expect(isAlive(child))
        await program.stop(patience: .milliseconds(200))
        #expect(await program.end() == .signaled(SIGKILL))
        for _ in 0..<200 where isAlive(child) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!isAlive(child))
    }

    @Test("Waiting with a time limit gives up without disturbing the program")
    func timeLimit() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = try start("sleep 30")
        #expect(await program.end(within: .milliseconds(50)) == nil)
        #expect(program.isRunning)
        await program.stop(patience: .seconds(2))
        #expect(!program.isRunning)
    }

    @Test("A signal after the end goes nowhere")
    func afterTheEnd() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = try start("exit 0")
        _ = await program.end()
        // Its number is free again. If anything has it by now, it must not notice.
        program.signal(SIGKILL)
        await program.stop(patience: .milliseconds(10))
        #expect(await program.end() == .exited(0))
    }

    @Test("Says why a program didn't start")
    func failures() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        func sentence(_ command: String) -> String? {
            do {
                _ = try ChildProcess(
                    .init(
                        command: [command], directory: folder.path, environment: ["PATH": "/usr/bin"],
                        log: folder.appending(path: "render.log").path))
                return nil
            } catch { return (error as? ChildProcess.LaunchFailure)?.sentence }
        }
        #expect(sentence("no-such-renderer") == "no-such-renderer wasn't found")
        FileManager.default.createFile(
            atPath: folder.appending(path: "notes.txt").path, contents: Data("x".utf8))
        #expect(sentence("./notes.txt")?.contains("can't be run") == true)
    }

    @Test("What is said about a program beforehand agrees with whether it starts")
    func obstacle() async throws {
        let folder = URL.temporaryDirectory.appending(path: "obstacle-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder + "/bin", withIntermediateDirectories: true)
        for (file, mode) in [
            ("here", 0o755), ("plain", 0o644), ("bin/listed", 0o755), ("bin/unlisted", 0o644),
        ] {
            let script = Data("#!/bin/sh\n".utf8)
            #expect(FileManager.default.createFile(atPath: "\(folder)/\(file)", contents: script))
            chmod("\(folder)/\(file)", mode_t(mode))
        }
        for program in [
            "here", "./here", "\(folder)/here", "plain", "./plain", "bin", "./bin", "listed", "unlisted",
            "none", "./none", "plain/none", "~/here", "bin/listed", "sh",
        ] {
            for path in [folder + "/bin", nil] {
                let setup = ChildProcess.Setup(
                    command: [program], directory: folder, environment: path.map { ["PATH": $0] } ?? [:],
                    log: folder + "/log")
                let process = try? ChildProcess(setup)
                _ = await process?.end()
                let obstacle = ChildProcess.obstacle(to: program, in: path, from: folder)
                #expect((process == nil) == (obstacle != nil), "\(program): \(String(describing: obstacle))")
            }
        }
    }

    @Test("A program doesn't run before it was announced, and never if that fails")
    func willRun() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let setup = ChildProcess.Setup(
            command: ["/bin/sh", "-c", "echo ran"], directory: folder.path, environment: [:],
            log: folder.appending(path: "render.log").path)
        let path = folder.appending(path: "render.log")
        let program = try ChildProcess(setup) { id in
            #expect(kill(id, 0) == 0)
            Thread.sleep(forTimeInterval: 0.2)
            let said = try String(contentsOf: path, encoding: .utf8)
            #expect(said.isEmpty)
        }
        #expect(await program.end().isSuccess)
        #expect(try log() == "ran\n")

        struct NoRecord: Error {}
        let (ids, report) = AsyncStream<pid_t>.makeStream()
        #expect(throws: NoRecord.self) {
            _ = try ChildProcess(setup) {
                report.yield($0)
                throw NoRecord()
            }
        }
        report.finish()
        for await id in ids { #expect(!isAlive(id)) }
        #expect(try log() == "ran\n")
    }

    @Test("What a program started ends with it when it crashes")
    func crashWithChildren() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = try start("sleep 30 & echo child $!; kill -KILL $$")
        #expect(await program.end() == .signaled(SIGKILL))
        let child = try #require(pid_t(try log().split(separator: " ")[1].dropLast()))
        for _ in 0..<200 where isAlive(child) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!isAlive(child))
    }

    @Test("What a program started ends with it when it is stopped, even if it quits politely itself")
    func politeStopWithChildren() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = try start(
            "trap 'exit 0' INT; (trap '' INT TERM; exec sleep 30) & echo child $!; while true; do sleep 0.1; done"
        )
        try await waitForLog("child")
        await program.stop()
        #expect(await program.end() == .exited(0))
        let child = try #require(pid_t(try log().split(separator: " ")[1].dropLast()))
        for _ in 0..<200 where isAlive(child) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!isAlive(child))
    }

    @Test("A missing folder or log is told apart from a missing program, because a drive may come back")
    func whatIsMissing() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        func failure(directory: String? = nil, log: String? = nil, program: String = "/bin/echo")
            -> ChildProcess.LaunchFailure?
        {
            do {
                _ = try ChildProcess(
                    .init(
                        command: [program], directory: directory ?? folder.path, environment: [:],
                        log: log ?? folder.appending(path: "render.log").path))
                return nil
            } catch { return error as? ChildProcess.LaunchFailure }
        }
        let gone = folder.appending(path: "gone").path
        #expect(failure(directory: gone)?.sentence == "The folder \(gone) isn't there")
        #expect(failure(directory: gone)?.mayPass == true)
        #expect(failure(log: gone + "/render.log")?.mayPass == true)
        #expect(failure(program: "/no/such/program")?.sentence == "/no/such/program wasn't found")
        #expect(failure(program: "/no/such/program")?.mayPass == false)
    }

    @Test("Starts that fail leave no files open", .serialized)
    func leaks() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        func openPipes() -> Int {
            (0..<4096).count { file in
                var info = stat()
                return fstat(Int32(file), &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
            }
        }
        let before = openPipes()
        let starts = 500
        for _ in 0..<starts {
            _ = try? ChildProcess(
                .init(
                    command: ["/no/such/program"], directory: folder.path, environment: [:],
                    log: folder.appending(path: "render.log").path, hasChannel: true))
        }
        // Tests that run at the same time open some of their own, but far fewer than one for each start.
        #expect(openPipes() - before < starts / 2)
    }
}
