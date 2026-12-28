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
        case $line in *'"quit"'*) echo quit; exit 0 ;; esac
        frame=$(echo "$line" | sed 's/.*"frame":\([0-9]*\).*/\1/')
        into=$(echo "$line" | sed 's/.*"into":"\([^"]*\)".*/\1/; s/\\//g')
        say 'not json'
        say "{\"event\":\"progress\",\"frame\":$frame,\"sample\":5,\"samples\":10}"
        [ "$frame" = "$CRASH_ON" ] && kill -SEGV $$
        [ "$frame" = "$FAIL_ON" ] && { say "{\"event\":\"failed\",\"frame\":$frame,\"message\":\"Out of memory\"}"; continue; }
        mkdir -p "$into"; echo image > "$into/$frame.png"
        say "{\"event\":\"wrote\",\"frame\":$frame,\"files\":[\"$frame.png\"],\"seconds\":0.1}"
    done
    echo alone
    """#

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
            log: folder.appending(path: "render.log").path)
    }

    private func render(_ frame: Int, with worker: BlenderWorker) async throws -> [String] {
        try await worker.render(frame, into: folder.appending(path: "staging/\(frame)").path) { _, _ in }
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
        let files = try await worker.render(5, into: folder.appending(path: "staging/5").path) {
            report.yield([$0, $1])
        }
        report.finish()
        #expect(files == ["5.png"])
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
}
