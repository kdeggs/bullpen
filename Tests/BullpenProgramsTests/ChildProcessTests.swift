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
}
