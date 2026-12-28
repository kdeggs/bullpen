import BullpenCore
import Foundation
import Testing

@testable import BullpenPrograms

/// A pretend Blender, written in shell. It takes the same options and talks over the same channel as the driver.
private let pretendBlender = #"""
    #!/bin/sh
    say() { echo "$1" >&4; }
    [ "$REFUSE" ] && { say '{"event":"failed","message":"This scene saves a movie file"}'; exit 1; }
    [ "$QUIT_EARLY" ] && exit 7
    say '{"event":"ready","blender":"5.2","engine":"CYCLES","first":1,"last":9,"step":4,"width":64,"height":36,"format":"PNG","fps":24,"folder":"/out","files":["/a.blend"]}'
    while read -r line <&3; do
        case $line in *'"quit"'*) echo quit; [ "$STAY" ] && sleep 20; exit 0 ;; esac
        frame=$(echo "$line" | sed 's/.*"frame":\([0-9]*\).*/\1/')
        into=$(echo "$line" | sed 's/.*"into":"\([^"]*\)".*/\1/; s/\\//g')
        say 'not json'
        say "{\"event\":\"progress\",\"frame\":$frame,\"sample\":5,\"samples\":10}"
        [ "$frame" = "$CRASH_ON" ] && { [ "$HELPER" ] && sleep 20 & kill -SEGV $$; }
        [ "$frame" = "$HANG_ON" ] && sleep 20
        [ "$frame" = "$FAIL_ON" ] && { say "{\"event\":\"failed\",\"frame\":$frame,\"message\":\"Out of memory\"}"; continue; }
        mkdir -p "$into"; echo image > "$into/$frame.png"
        say "{\"event\":\"wrote\",\"frame\":$frame,\"files\":[\"$frame.png\"],\"seconds\":0.1}"
    done
    echo alone
    """#

extension FrameWorker {
    func open() async throws -> SceneFacts { try await open(willRun: { _ in }) }
}

@Suite("Talking to Blender", .timeLimit(.minutes(1)))
struct BlenderWorkerTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let program = folder.appending(path: "blender")
        try pretendBlender.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
    }

    private func worker(_ arguments: String = "-b a.blend -a", _ behavior: [String: String] = [:]) throws
        -> BlenderWorker
    {
        let command = try BlenderCommand(
            [folder.appending(path: "blender").path] + arguments.split(separator: " ").map(String.init))
        return BlenderWorker(
            command, driver: "/driver.py", directory: folder.path,
            environment: ["PATH": "/usr/bin:/bin"].merging(behavior) { $1 },
            log: folder.appending(path: "render.log").path, patience: .milliseconds(300))
    }

    /// Returns what was saved.
    private func render(_ frame: Int, with worker: BlenderWorker) async throws -> [String] {
        let into = folder.appending(path: "staging/\(frame)").path
        try await worker.render(frame, into: into) { _, _ in }
        return try FileManager.default.contentsOfDirectory(atPath: into)
    }

    private func remove() { try? FileManager.default.removeItem(at: folder) }

    @Test("Frames come out in the order they are asked for, with progress")
    func frames() async throws {
        defer { remove() }
        let worker = try worker()
        let facts = try await worker.open()
        #expect(facts.program == "Blender 5.2")
        #expect(facts.frames == FrameSet([1, 5, 9]))
        #expect(facts.files == ["/a.blend"])
        let (progress, report) = AsyncStream<[Int]>.makeStream()
        try await worker.render(5, into: folder.appending(path: "staging/5").path) {
            report.yield([$0, $1])
        }
        report.finish()
        #expect(await progress.reduce(into: []) { $0.append($1) } == [[5, 10]])
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "staging/5/5.png").path))
        #expect(try await render(1, with: worker) == ["1.png"])
        await worker.close()
        #expect(await worker.program == nil)
        #expect(try String(contentsOf: folder.appending(path: "render.log"), encoding: .utf8) == "quit\n")
    }

    @Test("Frames named in the command win over the scene's range")
    func askedFrames() async throws {
        defer { remove() }
        let worker = try worker("-b a.blend -f 2,4")
        #expect(try await worker.open().frames == FrameSet([2, 4]))
        await worker.close()
    }

    @Test("A frame that fails leaves Blender open for the next one")
    func failedFrame() async throws {
        defer { remove() }
        let worker = try worker("-b a.blend -a", ["FAIL_ON": "5"])
        _ = try await worker.open()
        await #expect(throws: FrameFailure.failed("Out of memory")) { try await render(5, with: worker) }
        #expect(try await render(9, with: worker) == ["9.png"])
        await worker.close()
    }

    @Test("A crash is noticed, and Blender can be opened again")
    func crash() async throws {
        defer { remove() }
        let worker = try worker("-b a.blend -a", ["CRASH_ON": "5"])
        _ = try await worker.open()
        await #expect(throws: FrameFailure.ended(.signaled(SIGSEGV))) { try await render(5, with: worker) }
        #expect(await worker.program == nil)
        _ = try await worker.open()
        #expect(try await render(1, with: worker) == ["1.png"])
        await worker.close()
    }

    @Test("A scene that can't work is told apart from a program that quits")
    func cannotStart() async throws {
        defer { remove() }
        let refusing = try worker("-b a.blend -a", ["REFUSE": "1"])
        await #expect(throws: FrameFailure.impossible("This scene saves a movie file")) {
            try await refusing.open()
        }
        await refusing.close()
        let quitting = try worker("-b a.blend -a", ["QUIT_EARLY": "1"])
        await #expect(throws: FrameFailure.ended(.exited(7))) { try await quitting.open() }
    }

    @Test("A Blender that doesn't quit when asked is ended")
    func staysOpen() async throws {
        defer { remove() }
        let worker = try worker("-b a.blend -a", ["STAY": "1"])
        _ = try await worker.open()
        let program = try #require(await worker.program)
        await worker.close()
        #expect(!program.isRunning)
    }

    @Test("A crash is noticed at once, even if a helper keeps the line open")
    func crashWithHelper() async throws {
        defer { remove() }
        let worker = try worker("-b a.blend -a", ["CRASH_ON": "5", "HELPER": "1"])
        _ = try await worker.open()
        let began = ContinuousClock.now
        await #expect(throws: FrameFailure.ended(.signaled(SIGSEGV))) { try await render(5, with: worker) }
        #expect(ContinuousClock.now - began < .seconds(10))
    }

    @Test("Interrupted in the middle of a frame, it ends and never starts again")
    func interrupt() async throws {
        defer { remove() }
        let worker = try worker("-b a.blend -a", ["HANG_ON": "5"])
        _ = try await worker.open()
        let rendering = Task { try await render(5, with: worker) }
        try await Task.sleep(for: .milliseconds(200))
        await worker.interrupt()
        await #expect(throws: FrameFailure.interrupted) { try await rendering.value }
        #expect(await worker.program == nil)
        await #expect(throws: FrameFailure.interrupted) { try await worker.open() }
        #expect(await worker.program == nil)
    }
}

@Suite("One command for each frame", .timeLimit(.minutes(1)))
struct CommandWorkerTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    private func remove() { try? FileManager.default.removeItem(at: folder) }

    private func worker(_ command: String...) -> CommandWorker {
        CommandWorker(
            command, frames: FrameSet([1, 2]),
            setup: .init(
                command: [], directory: folder.path, environment: ["PATH": "/usr/bin:/bin"],
                log: folder.appending(path: "render.log").path))
    }

    @Test("The frame number and the folder take their places in the command")
    func fill() {
        defer { remove() }
        let filled = CommandWorker.fill(
            ["render", "{frame}", "--out={into}/{frame:4}.png", "{frame:2}"], frame: 7, into: "/a b")
        #expect(filled == ["render", "7", "--out=/a b/0007.png", "07"])
        #expect(CommandWorker.fill(["{frame:4}"], frame: -3, into: "") == ["-0003"])
        #expect(CommandWorker.fill(["{frame:2}"], frame: 1234, into: "") == ["1234"])
    }

    @Test("A command without a place for the frame or the folder is refused, and says what is missing")
    func incomplete() async throws {
        defer { remove() }
        for (command, missing) in [(["render", "{into}"], "{frame}"), (["render", "{frame}"], "{into}")] {
            let sentence = try #require(CommandWorker.problem(with: command))
            #expect(sentence.contains(missing))
        }
        await #expect(throws: FrameFailure.self) { try await worker("render").open() }
    }

    @Test("Each frame runs the command once, and every program is announced first")
    func frames() async throws {
        defer { remove() }
        let worker = worker("/bin/sh", "-c", "echo image > \"$0/$1.png\"", "{into}", "{frame}")
        let (programs, report) = AsyncStream<pid_t>.makeStream()
        #expect(try await worker.open(willRun: { report.yield($0) }).frames == FrameSet([1, 2]))
        for frame in [1, 2] { try await worker.render(frame, into: folder.path) { _, _ in } }
        report.finish()
        #expect(await programs.reduce(into: Set()) { $0.insert($1) }.count == 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(files == ["1.png", "2.png", "render.log"])
        #expect(await worker.program == nil)
    }

    @Test("A command that ends with an error made no frame, whatever it saved")
    func failure() async throws {
        defer { remove() }
        let worker = worker("/bin/sh", "-c", "echo image > \"$0/$1.png\"; exit 4", "{into}", "{frame}")
        _ = try await worker.open()
        await #expect(throws: FrameFailure.failed("The render program quit with code 4")) {
            try await worker.render(1, into: folder.path) { _, _ in }
        }
    }

    @Test("Interrupted, it ends the command and starts no other")
    func interrupt() async throws {
        defer { remove() }
        let worker = worker("/bin/sleep", "20", "{into}", "{frame}")
        let sleeper = CommandWorker(
            ["/bin/sh", "-c", "exec sleep 20", "{into}", "{frame}"], frames: nil,
            setup: .init(
                command: [], directory: folder.path, environment: [:],
                log: folder.appending(path: "render.log").path))
        _ = try await sleeper.open()
        let rendering = Task { try await sleeper.render(1, into: folder.path) { _, _ in } }
        while await sleeper.program == nil { await Task.yield() }
        await sleeper.interrupt()
        await #expect(throws: FrameFailure.interrupted) { try await rendering.value }
        await worker.interrupt()
        await #expect(throws: FrameFailure.interrupted) {
            try await worker.render(1, into: folder.path) { _, _ in }
        }
    }
}
