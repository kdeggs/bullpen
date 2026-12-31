import BullpenCore
import Foundation
import Synchronization
import Testing

@testable import BullpenPrograms

/// Answers each question with the next line of the file `answers`.
private let scriptedDriver = #"""
    #!/bin/sh
    exec 5< answers
    while read -r answer <&5; do printf '%s\n' "$answer" >&4; read -r ask <&3; done
    """#

@Suite("Talking to the driver of a plug-in", .timeLimit(.minutes(1)))
struct DriverWorkerTests {
    private let folder = FileManager.default.temporaryDirectory.appending(
        path: "bullpen-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(scriptedDriver.utf8).write(to: folder.appending(path: "driver"))
    }
    private func remove() { try? FileManager.default.removeItem(at: folder) }

    private func worker(
        frames: FrameSet? = nil, environment: [String: String] = [:], _ answers: String...
    ) throws -> DriverWorker {
        try Data((answers.joined(separator: "\n") + "\n").utf8).write(to: folder.appending(path: "answers"))
        return DriverWorker(
            ChildProcess.Setup(
                command: ["/bin/sh", "driver"], directory: folder.path, environment: environment,
                log: folder.appending(path: "log").path),
            name: "Sample", frames: frames, patience: .milliseconds(300))
    }

    @Test("The program says its own name and version, and the scene its frames")
    func ready() async throws {
        defer { remove() }
        let worker = try worker(
            #"{"event":"ready","program":"Sampler 2.1","first":2,"last":8,"step":3,"later":{"a":1}}"#)
        let facts = try await worker.open()
        #expect(facts.program == "Sampler 2.1" && facts.frames == FrameSet([2, 5, 8]))
        await worker.close()
    }

    @Test("The frames somebody asked for win, and a range that nobody can mean counts as none")
    func frames() async throws {
        defer { remove() }
        let asked = try worker(frames: FrameSet([4]), #"{"event":"ready","first":1,"last":9}"#)
        #expect(try await asked.open().frames == FrameSet([4]))
        await asked.close()
        let endless = try worker(#"{"event":"ready","first":1,"last":9000000000000000000}"#)
        let facts = try await endless.open()
        #expect(facts.frames == nil && facts.program == nil)
        await endless.close()
    }

    @Test("An answer with a wrong value ends the wait for it, and names the value")
    func wrongValue() async throws {
        defer { remove() }
        let loading = try worker(#"{"event":"ready","width":"wide"}"#)
        await #expect(
            throws: FrameFailure.impossible(#"The driver sent "ready" with a wrong value for width"#)
        ) { try await loading.open() }
        await loading.close()
        let rendering = try worker(#"{"event":"ready"}"#, #"{"event":"wrote","frame":"3"}"#)
        _ = try await rendering.open()
        await #expect(throws: FrameFailure.failed(#"The driver sent "wrote" with a wrong value for frame"#)) {
            try await rendering.render(3, into: folder.path) { _, _ in }
        }
        await rendering.close()
        let fraction = try worker(#"{"event":"ready","height":9,"width":10.5}"#)
        await #expect(
            throws: FrameFailure.impossible(#"The driver sent "ready" with a wrong value for width"#)
        ) { try await fraction.open() }
        await fraction.close()
    }

    @Test("A scene with more frames than a job can have is refused, before anything is written down")
    func tooManyFrames() async throws {
        defer { remove() }
        let endless = try worker(#"{"event":"ready","first":0,"last":1048574}"#)
        let problem = await #expect(throws: FrameFailure.self) { try await endless.open() }
        guard case .impossible(let words)? = problem else { return #expect(Bool(false), "\(problem as Any)") }
        #expect(words.contains("more than 1,000,000 frames"))
        await endless.close()
        let fits = try worker(#"{"event":"ready","first":0,"last":1048574,"step":2}"#)
        let frames = try #require(try await fits.open().frames)
        #expect(try JSONDecoder().decode(FrameSet.self, from: JSONEncoder().encode(frames)) == frames)
        await fits.close()
    }

    @Test("What a driver says about itself can't reach further than it should")
    func untidy() async throws {
        defer { remove() }
        let worker = try worker(
            #"{"event":"ready","program":"\u001b[31mSampler\n2.1","width":-5,"height":0,"folder":"frames","files":["a","/b"]}"#,
            #"{"event":"failed","message":"No\r\nlight"}"#)
        let facts = try await worker.open()
        #expect(facts.program == "[31mSampler 2.1" && facts.width == nil && facts.height == nil)
        #expect(facts.folder == nil && facts.files == ["/b"], "a path has to say where it begins")
        await #expect(throws: FrameFailure.failed("No  light")) {
            try await worker.render(1, into: folder.path) { _, _ in }
        }
        await worker.close()
    }

    @Test("Progress that nobody can mean is left out, so that nothing trips over the numbers")
    func wildProgress() async throws {
        defer { remove() }
        let worker = try worker(#"{"event":"ready","samples":9000000000000000000}"#, "")
        #expect(try await worker.open().samples == nil)
        await worker.close()
        let lines = [
            (9_000_000_000_000_000_000, 9_000_000_000_000_000_000), (5, 0), (-4, 8), (9, 8), (3, 8),
        ].map { #"echo '{"event":"progress","frame":1,"sample":\#($0),"samples":\#($1)}' >&4"# }
        try Data(
            ([#"echo '{"event":"ready"}' >&4"#, "read -r ask <&3"] + lines + [
                #"echo '{"event":"wrote","frame":1}' >&4"#
            ])
            .joined(separator: "\n").utf8
        ).write(to: folder.appending(path: "driver"))
        let wild = try self.worker()
        _ = try await wild.open()
        let seen = Mutex<[[Int]]>([])
        try await wild.render(1, into: folder.path) { done, total in
            seen.withLock { $0.append([done, total]) }
        }
        #expect(seen.withLock { $0 } == [[0, 8], [8, 8], [3, 8]])
        await wild.close()
    }

    @Test("An answer that isn't valid JSON ends the wait for it, and other lines are skipped")
    func brokenAnswer() async throws {
        defer { remove() }
        func worker(_ lines: String) throws -> DriverWorker {
            try Data(lines.utf8).write(to: folder.appending(path: "driver"))
            return try self.worker()
        }
        let ready = try worker(#"echo '{"event": "ready", "fps": NaN}' >&4; read -r ask <&3"#)
        let words = "The driver sent an answer that isn't valid JSON"
        await #expect(throws: FrameFailure.impossible(words)) { try await ready.open() }
        await ready.close()
        // A letter as an old encoding writes it.
        let failed = try worker(
            #"""
            echo 'hello {"event"' >&4; echo '{"event":"ready"}' >&4; read -r ask <&3
            echo '{"event": "progress", "sample": NaN}' >&4; printf '{"event":"failed","message":"K\351se"}\n' >&4
            read -r ask <&3
            """#)
        _ = try await failed.open()
        await #expect(throws: FrameFailure.failed(words)) {
            try await failed.render(1, into: folder.path) { _, _ in }
        }
        await failed.close()
        // From something that the program has started, perhaps.
        let foreign = try worker(
            #"""
            echo 'loaded {"event"}' >&4; echo '{"cache":"open"}' >&4; echo '[1' >&4; echo '{"event":"ready"}' >&4
            read -r ask <&3
            """#)
        _ = try await foreign.open()
        await foreign.close()
    }

    @Test("Numbers and paths that nobody can mean are left out")
    func wildFacts() async throws {
        defer { remove() }
        let worker = try worker(
            #"{"event":"ready","fps":1e300,"shutter":1e300,"noiseThreshold":-1,"folder":"/a\u001b[31m","look":"/Volumes/x/look.png","lookName":"AgX"}"#
        )
        let facts = try await worker.open()
        #expect(facts.fps == nil && facts.shutter == nil && facts.noiseThreshold == nil)
        #expect(facts.folder == nil && facts.look == nil && facts.lookName == nil)
        await worker.close()
        let good = try self.worker(
            environment: ["BULLPEN_LOOKS": "/home/looks/"],
            #"{"event":"ready","fps":23.976,"shutter":0.5,"noiseThreshold":0.01,"folder":"/a b","look":"/home/looks/a_0.png","lookName":"AgX"}"#
        )
        let usual = try await good.open()
        #expect(
            usual.fps == 23.976 && usual.shutter == 0.5 && usual.noiseThreshold == 0.01
                && usual.folder == "/a b")
        #expect(usual.look == "/home/looks/a_0.png" && usual.lookName == "AgX")
        await good.close()
    }

    @Test("What may turn out differently becomes a sentence, and nothing else does")
    func warnings() async throws {
        defer { remove() }
        let worker = try worker(
            #"{"event":"ready","outside":["/masks","/a\u0007b"],"unbaked":["Cape","Fire","Rain","Mane"],"lacksGPU":true}"#
        )
        let warnings = try await worker.open().warnings
        #expect(warnings.count == 3)
        #expect(warnings[0].hasPrefix("This scene also has File Output nodes that save to /masks"))
        #expect(warnings[1].contains("isn't baked: Cape, Fire, Rain and 1 more. "))
        #expect(warnings[2].contains("Blender isn't set up for it"))
        await worker.close()
        let usual = try self.worker(#"{"event":"ready","outside":[],"lacksGPU":false}"#)
        #expect(try await usual.open().warnings.isEmpty)
        await usual.close()
    }

    @Test("However an answer is broken, nobody waits for another one")
    func waysToBreak() async throws {
        defer { remove() }
        let words = "The driver sent an answer that isn't valid JSON"
        for line in [
            "{'event': 'ready'}", #"{"eve"#, "\t{\"event\": \"ready\"; }", "\u{FEFF}{\"event\": ready}",
        ] {
            let broken = try worker(line)
            await #expect(throws: FrameFailure.impossible(words), "\(line)") { try await broken.open() }
            await broken.close()
        }
        let nameless = try worker(#"{"event":5}"#)
        await #expect(throws: FrameFailure.impossible("The driver sent an event without a name")) {
            try await nameless.open()
        }
        await nameless.close()
    }

    @Test(
        "A folder can have any name that a drive allows, except one that changes the terminal",
        arguments: ["/shots/shot ", "/shots/👨‍👩‍👧", "/shots/می\u{200C}خواهم", "/ shots/é"])
    func folderNames(_ name: String) async throws {
        defer { remove() }
        let message = try JSONEncoder().encode(["event": "ready", "folder": name, "program": "Sampler 👨‍👩‍👧"])
        let worker = try worker(String(decoding: message, as: UTF8.self))
        let facts = try await worker.open()
        #expect(facts.folder == name && facts.program == "Sampler 👨‍👩‍👧")
        await worker.close()
    }

    @Test("A line that never ends counts as a mistake of the driver, and a long one is read quickly")
    func endlessLine() async throws {
        defer { remove() }
        let files = (0..<40_000).map { "\"/scenes/textures/some/longer/path/image-\($0).png\"" }.joined(
            separator: ",")
        let large = try worker(#"{"event":"ready","files":[\#(files)]}"#)
        #expect(try await large.open().files.count == 20_000, "more would slow down every look at the job")
        await large.close()
        let deep = (0..<5000).map { "\"/\(String(repeating: "a", count: 995))\($0 + 1000)\"" }.joined(
            separator: ",")
        let long = try worker(#"{"event":"ready","files":[\#(deep)]}"#)
        #expect(try await long.open().files.count == 2000)
        await long.close()
        try Data("#!/bin/sh\nexec head -c 40000000 /dev/zero | tr '\\0' x >&4\n".utf8).write(
            to: folder.appending(path: "driver"))
        let endless = try self.worker()
        await #expect(throws: FrameFailure.impossible("The driver sent a line that is too long")) {
            try await endless.open()
        }
        await endless.close()
    }

    @Test("An event that Bullpen doesn't know is skipped, whatever is in it")
    func unknownEvent() async throws {
        defer { remove() }
        try Data(
            #"""
            echo '{"event":"hello","message":{"a":1}}' >&4
            echo '{"event":"ready"}' >&4
            read -r ask <&3
            echo '{"event":"tile","samples":"4 of 9"}' >&4
            echo '{"event":"wrote","frame":1}' >&4
            """#.utf8
        ).write(to: folder.appending(path: "driver"))
        let worker = try worker()
        _ = try await worker.open()
        try await worker.render(1, into: folder.path) { _, _ in }
        await worker.close()
    }

    @Test("A failure without a reason names the program")
    func noReason() async throws {
        defer { remove() }
        let loading = try worker(#"{"event":"failed"}"#)
        await #expect(throws: FrameFailure.impossible("Sample can't render this scene")) {
            try await loading.open()
        }
        await loading.close()
        let rendering = try worker(#"{"event":"ready"}"#, #"{"event":"failed"}"#)
        _ = try await rendering.open()
        await #expect(throws: FrameFailure.failed("Sample didn't say why")) {
            try await rendering.render(3, into: folder.path) { _, _ in }
        }
        await rendering.close()
    }
}
