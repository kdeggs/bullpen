import BullpenCore
import BullpenMac
import BullpenProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BullpenCommand

/// The programs as they are built, beside the tests.
private let products = URL(filePath: #filePath).appending(path: "../../../.build/debug").standardized

/// The real service and the real command, with small shell scripts as renderers. Everything is in a folder of its own.
@Suite(
    "From the command to the frame", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: FileManager.default.isExecutableFile(atPath: products.appending(path: "bullpen").path)))
final class EndToEndTests: Sendable {
    private let folder = URL(filePath: "/tmp/bullpen-\(UInt32.random(in: 0 ... .max))")
    private var home: String { folder.appending(path: "home").path }
    private let service: Process

    struct Result: Sendable {
        var code: Int32
        var output: String
        var aside: String
        func json<Value: Decodable>(_: Value.Type) throws -> Value {
            try Wire.decoder.decode(Value.self, from: Data(output.utf8))
        }
    }

    init() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pixel =
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNoAAAAggCBd81ytgAAAABJRU5ErkJggg=="
        try Data(base64Encoded: pixel)!.write(to: folder.appending(path: "one.png"))
        try Data("#!/bin/sh\nsleep ${3:-0}\n[ \"$1\" = 13 ] && exit 9\ncp one.png \"$2/$1.png\"\n".utf8)
            .write(to: folder.appending(path: "render.sh"))
        chmod(folder.appending(path: "render.sh").path, 0o755)
        service = Process()
        try start(service)
        try await settings()
    }
    deinit {
        if service.isRunning { service.terminate() }
        try? FileManager.default.removeItem(at: folder)
    }

    private func environment(_ more: [String: String] = [:]) -> [String: String] {
        [
            "BULLPEN_HOME": home, "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
            // No test asks GitHub.
            "BULLPEN_TEST_FEED": folder.appending(path: "feed").absoluteString,
            // Room for several, whatever Mac this is and whatever else it renders.
            "BULLPEN_TEST_GPU_JOBS": "8", "BULLPEN_TEST_LEAST_MEMORY": "0",
            "BULLPEN_TEST_OUTSIDE_RENDERS": "0",
            "BULLPEN_TEST_GRACE": "1",
        ].merging(more) { $1 }
    }
    private func start(
        _ process: Process, variables: [String: String] = [:], log: FileHandle = .nullDevice
    ) throws {
        process.executableURL = products.appending(path: "bullpend")
        process.environment = environment(variables)
        process.standardError = log
        try process.run()
    }
    /// So that nothing on this Mac holds up the tests.
    private func settings() async throws {
        for (name, value) in [
            ("in-use", "no-limits"), ("memory-free", "0GB"), ("disk-free", "0GB"), ("battery", "off"),
            ("retries", "0"),
        ] {
            // The service may still be starting.
            var isSet = false
            for _ in 0..<50 where !isSet {
                isSet = try await bullpen("settings", name, value).code == 0
                if !isSet { try await Task.sleep(for: .milliseconds(100)) }
            }
            try #require(isSet, "\(name) \(value) was refused")
        }
    }

    /// Runs the command the way a shell would.
    private func bullpen(
        _ arguments: String..., input: String = "", variables: [String: String] = [:]
    ) async throws -> Result {
        try await bullpen(all: arguments, input: input, variables: variables)
    }

    private func bullpen(
        all arguments: [String], input: String = "", variables: [String: String] = [:]
    ) async throws -> Result {
        let (environment, folder) = (environment(variables), folder)
        // Waiting for a program blocks, so each one gets a thread of its own.
        return try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(
                    with: Swift.Result {
                        let files = folder.appending(path: "io-\(UUID().uuidString)")
                        let names = ["in", "out", "aside"].map { files.path + $0 }
                        try Data(input.utf8).write(to: URL(filePath: names[0]))
                        for name in names[1...] {
                            FileManager.default.createFile(atPath: name, contents: nil)
                        }
                        let process = Process()
                        process.executableURL = products.appending(path: "bullpen")
                        process.arguments = arguments
                        process.environment = environment
                        process.currentDirectoryURL = folder
                        process.standardInput = FileHandle(forReadingAtPath: names[0])
                        process.standardOutput = FileHandle(forWritingAtPath: names[1])
                        process.standardError = FileHandle(forWritingAtPath: names[2])
                        let isOver = DispatchSemaphore(value: 0)
                        process.terminationHandler = { _ in isOver.signal() }
                        try process.run()
                        isOver.wait()
                        let isExit = process.terminationReason == .exit
                        return Result(
                            code: isExit ? process.terminationStatus : -process.terminationStatus,
                            output: try String(contentsOfFile: names[1], encoding: .utf8),
                            aside: try String(contentsOfFile: names[2], encoding: .utf8))
                    })
            }
        }
    }

    @Test("A job goes from the command to finished frames, and every step can be read as JSON")
    func wholeJob() async throws {
        let added = try await bullpen(
            "add", "--cpu", "--memory", "1MB", "--frames", "1-3", "--to", "out", "--note", "Night", "--json",
            "--",
            "./render.sh", "{frame}", "{into}")
        #expect(added.code == 0)
        let job = try added.json(JobReport.self)
        #expect(job.name == "render.sh" && job.submittedBy == "Script" && job.note == "Night")
        let end = try await bullpen("wait", "\(job.job)", "--timeout", "30s", "--json")
        #expect(end.code == 0)
        #expect(try end.json(JobReport.self).framesDone == 3)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "out").path)
        #expect(files.filter { !$0.hasPrefix(".") }.sorted() == ["1.png", "2.png", "3.png"])
        #expect(
            try await bullpen("status", "--json").json(StatusAsk.Answer.self).ended.map(\.job) == [job.job])
        #expect(
            try await bullpen("log", "\(job.job)", "--json").json(LogAsk.Answer.self).lines.last?.kind
                == "finished")
        let settings = try await bullpen("settings", "--json").json(SettingsAsk.Answer.self).settings.map(
            \.name)
        #expect(settings.contains("gpu-jobs"))
        #expect(settings.contains("battery") == (PowerState.now() != nil), "only a Mac with one has that")
        #expect(try await bullpen("mac", "--json").json(MacReport.self).memoryTotalBytes > 0)
        let watched = try await bullpen("watch", "out", "--frames", "1-4", "--once")
        #expect(watched.output.contains("3 of 4") && watched.output.contains("Missing       4"))
    }

    @Test("Each way a job can end has its own exit code")
    func exitCodes() async throws {
        func add(_ frames: String, _ more: String...) async throws -> String {
            let process =
                ["add", "--cpu", "--memory", "1MB", "--frames", frames, "--to", "out\(frames)", "--json"]
                + more
            let result = try await bullpen(all: process + ["--", "./render.sh", "{frame}", "{into}", "0.3"])
            return "\(try result.json(JobReport.self).job)"
        }
        let failing = try await add("13")
        #expect(try await bullpen("wait", failing).code == 1)
        let testing = try await add("1-3", "--test-frames", "2")
        let approval = try await bullpen("wait", testing)
        #expect(approval.code == 4 && approval.output.contains("bullpen approve \(testing)"))
        #expect(try await bullpen("approve", testing).code == 0)
        #expect(try await bullpen("wait", testing).code == 0)
        let long = try await add("1-200")
        let running = try await bullpen("wait", long, "--timeout", "1s")
        #expect(running.code == 5 && running.output.contains("bullpen wait \(long) --timeout 1s"))
        #expect(try await bullpen("cancel", long, "--as", "Somebody else").code == 4)
        #expect(try await bullpen("cancel", long).code == 0)
        #expect(try await bullpen("wait", long).code == 6)
        #expect(try await bullpen("show", "999").code == 2)
        // A frame that is there already pauses the job until somebody decides.
        let again = try await add("1-3")
        let paused = try await bullpen("wait", again)
        #expect(paused.code == 7 && paused.output.contains("--replace"))
        #expect(try await bullpen("resume", again, "--replace").code == 0)
        #expect(try await bullpen("wait", again).code == 0)
        #expect(try await bullpen("add", "render").code == 2)
        #expect(try await bullpen("settings", "gpu-jobs", "many").code == 2)
        #expect(try await bullpen("status", variables: ["BULLPEN_HOME": "/tmp/bullpen-none"]).code == 3)
    }

    @Test("A wait for several jobs returns once all of them are over, or with --next after the first")
    func waitForSeveral() async throws {
        func add(_ name: String, _ frames: String, _ more: String...) async throws -> String {
            let add = ["add", "--cpu", "--memory", "1MB", "--name", name, "--to", name, "--frames", frames]
            let result = try await bullpen(
                all: add + more + ["--json", "--", "./render.sh", "{frame}", "{into}", "0.3"])
            return "\(try result.json(JobReport.self).job)"
        }
        let (long, short) = (try await add("long", "1-200"), try await add("short", "1"))
        let first = try await bullpen("wait", long, short, long, "--next", "--timeout", "30s")
        #expect(first.code == 0 && first.output.contains("short, 1 frame"), "\(first)")
        #expect(!first.output.contains("long") && first.output.contains("bullpen wait \(long) --timeout 30s"))
        let object = try await bullpen("wait", long, short, "--next", "--json").json(WaitCommand.Several.self)
        #expect(object.jobs.map(\.name) == ["short"] && object.rest.map(\.description) == [long])

        let late = try await bullpen("wait", short, long, "--timeout", "1s")
        #expect(late.code == 5 && late.output.contains("1 of 2 jobs has ended"), "\(late)")
        #expect(late.output.contains("Job \(long) is rendering"))
        #expect(late.output.contains("bullpen wait \(short) \(long) --timeout 1s"))

        let failing = try await add("failing", "13")
        #expect(try await bullpen("wait", failing, short, "--timeout", "30s").code == 1)
        let testing = try await add("testing", "1-3", "--test-frames", "2")
        #expect(try await bullpen("cancel", long).code == 0)
        let all = try await bullpen("wait", long, failing, testing, short, "--timeout", "30s", "--json")
        let reports = try all.json(WaitCommand.Several.self)
        #expect(all.code == 4 && reports.rest.isEmpty)
        #expect(reports.jobs.map(\.state) == [.cancelled, .failed, .needsApproval, .finished])

        let unknown = try await bullpen("wait", testing, "999")
        #expect(unknown.code == 2 && unknown.aside.contains("999") && unknown.output.isEmpty)
    }

    @Test("A wait for several jobs goes on while the service restarts")
    func waitAroundRestart() async throws {
        for name in ["one", "two"] {
            let added = try await bullpen(
                "add", "--cpu", "--memory", "1MB", "--to", name, "--frames", "1-6", "--", "./render.sh",
                "{frame}", "{into}", "0.5")
            #expect(added.code == 0)
        }
        async let waited = bullpen("wait", "1", "2", "--timeout", "60s")
        try await Task.sleep(for: .seconds(1))
        service.terminate()
        service.waitUntilExit()
        try await Task.sleep(for: .seconds(3))
        let second = Process()
        try start(second)
        defer { second.terminate() }
        let end = try await waited
        #expect(end.code == 0, "\(end)")
    }

    @Test("A turn leaves the script its input, output, variables, folder and exit code")
    func turn() async throws {
        let script = "read line; echo \"$line $COLOR $(basename \"$PWD\")\"; echo oops >&2; exit 42"
        let result = try await bullpen(
            "turn", "--cpu", "--", "/bin/sh", "-c", script, input: "hello\n", variables: ["COLOR": "red"])
        #expect(result.code == 42)
        #expect(
            result.output == "hello red \(folder.lastPathComponent)\n",
            "nothing of Bullpen's own may be in there")
        #expect(result.aside.contains("oops\n"))
        #expect(try await bullpen("turn", "--cpu", "--", "/bin/sh", "-c", "kill -TERM $$").code == -SIGTERM)
        #expect(try await bullpen("turn", "--cpu", "--", "/no/such/script").code == 127)
        let without = try await bullpen(
            "turn", "--", "/usr/bin/touch", "ran", variables: ["BULLPEN_HOME": "/tmp/bullpen-none"])
        #expect(without.code == 125)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "ran").path))
    }

    @Test("A script inherits the signals of its caller, and nothing that Bullpen changed for itself")
    func inheritedSignals() async throws {
        let script = """
            import signal
            print(sorted(int(s) for s in signal.pthread_sigmask(signal.SIG_BLOCK, [])))
            print([int(s) for s in signal.valid_signals() if signal.getsignal(s) == signal.SIG_IGN])
            """
        let plain = Process()
        plain.executableURL = URL(filePath: "/usr/bin/python3")
        plain.arguments = ["-c", script]
        let pipe = Pipe()
        plain.standardOutput = pipe
        try plain.run()
        let expected = String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        let result = try await bullpen("turn", "--cpu", "--", "/usr/bin/python3", "-c", script)
        #expect(result.output == expected && result.code == 0)
    }

    @Test("What the caller wanted ignored stays ignored, as with nohup")
    func ignoredSignals() async throws {
        // The shell ignores the signal, and so does everything it starts.
        let bullpen = products.appending(path: "bullpen").path
        let script =
            "trap '' HUP; '\(bullpen)' turn --cpu -- /bin/sh -c 'kill -HUP $$; kill -HUP $PPID; sleep 0.3; echo alive'"
        let result = try await self.bullpen("turn", "--cpu", "--", "/bin/sh", "-c", script)
        #expect(result.output == "alive\n" && result.code == 0)
    }

    @Test("A script that is saved again while it waits for its turn runs, and everybody hears about it")
    func savedAgain() async throws {
        let (script, colors) = (folder.appending(path: "look.sh"), folder.appending(path: "colors.json"))
        try Data("echo old\n".utf8).write(to: script)
        try Data("1".utf8).write(to: colors)
        let old = Date(timeIntervalSinceNow: -600)
        for file in [script, colors] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }
        async let waiting = bullpen(
            "turn", "--cpu", "--priority", "hold", "--input", "colors.json", "--", "/bin/sh", "look.sh")
        try await until("it is on hold") {
            (try? await bullpen("status", "1", "--json").json(JobReport.self))?.state == .held
        }
        try await Task.sleep(for: .milliseconds(1100))
        try Data("echo new\n".utf8).write(to: script)
        try FileManager.default.removeItem(at: colors)
        #expect(try await bullpen("priority", "1", "automatic").code == 0)
        let turn = try await waiting
        #expect(turn.code == 0 && turn.output == "new\n")
        let lines = turn.aside.split(separator: "\n").map(String.init)
        let said = lines.firstIndex(
            of: "look.sh was saved again while the job was waiting. The script runs with the newer version.")
        let start = lines.firstIndex { $0.hasPrefix("Starting") }
        #expect(try #require(said) < (try #require(start)), "\(turn.aside)")
        #expect(lines.contains("colors.json was no longer there when the job started."))
        let report = try await bullpen("show", "1", "--json").json(JobReport.self)
        #expect(report.details?.filesChanged?.map(\.name) == ["look.sh", "colors.json"])
        for command in ["show", "wait"] {
            let words = try await bullpen(command, "1").output
            let line = try #require(
                words.split(separator: "\n").first { $0.contains("look.sh was saved ") })
            #expect(line.hasSuffix(". The job started with the newer version"), "\(words)")
            #expect(words.contains("colors.json was no longer there when the job started\n"))
        }

        // The same for a job that Bullpen runs itself.
        #expect(
            try await bullpen("add", "--cpu", "--priority", "hold", "--", "/bin/sh", "look.sh").code == 0)
        try await Task.sleep(for: .milliseconds(1100))
        try Data("echo newer\n".utf8).write(to: script)
        #expect(try await bullpen("priority", "2", "automatic").code == 0)
        try await until("it ended") {
            try await bullpen("status", "2", "--json").json(JobReport.self).hasEnded
        }
        let end = try await bullpen("wait", "2").output
        #expect(end.contains("The job started with the newer version"), "\(end)")
        let log = try await bullpen("log", "2").output
        #expect(log.contains("look.sh was saved again while the job was waiting"), "\(log)")
    }

    @Test("A file that is named and isn't there is refused before anything is queued")
    func missingInput() async throws {
        for (command, code) in [("add", Int32(2)), ("run", 2), ("turn", 125)] {
            let result = try await bullpen(command, "--input", "none.json", "--", "/usr/bin/touch", "ran")
            #expect(result.code == code && result.aside.contains("There is no file"), "\(result)")
        }
        #expect(try await bullpen("status", "1").code == 2)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "ran").path))
    }

    @Test("A script names an image for its job, and another one after its turn is over")
    func images() async throws {
        let bullpen = products.appending(path: "bullpen").path
        let turn = try await self.bullpen(
            "turn", "--cpu", "--", "/bin/sh", "-c", "cp one.png look.png && '\(bullpen)' image look.png")
        #expect(
            turn.code == 0 && turn.output.contains("/look.png is now the image of sh, job 1.\n"), "\(turn)")
        #expect(turn.output.contains("give that job the same name"), "nothing can be compared with it yet")
        let look = try #require(try await self.bullpen("status", "1", "--json").json(JobReport.self).image)
        #expect(look.file.hasSuffix("/look.png") && look.width == 1 && look.height == 1)
        #expect(look.original() == .same && FileManager.default.fileExists(atPath: look.copyFile))

        try FileManager.default.copyItem(
            at: folder.appending(path: "one.png"), to: folder.appending(path: "graded.png"))
        let after = try await self.bullpen("image", "graded.png", "--job", "1", "--json")
        #expect(try after.json(JobReport.self).image?.file.hasSuffix("/graded.png") == true)
        #expect(
            try await self.bullpen("show", "1", "--json").json(JobReport.self).details?.images?.count == 2)
        let wait = try await self.bullpen("wait", "1")
        #expect(
            wait.code == 0 && wait.output.contains("  Image         ") && wait.output.contains("/graded.png"))

        // With a second version there is something to compare, and its note says what is different.
        let second = try await self.bullpen(
            "turn", "--cpu", "--note", "Warmer", "--", "/bin/sh", "-c", "'\(bullpen)' image look.png")
        #expect(second.code == 0 && !second.output.contains("the same name"), "\(second)")
        #expect(try await self.bullpen("show", "2", "--json").json(JobReport.self).note == "Warmer")

        // A command that Bullpen runs itself doesn't know who submitted it.
        let run = try await self.bullpen(
            "run", "--cpu", "--as", "Somebody", "--", "/bin/sh", "-c", "'\(bullpen)' image look.png")
        #expect(run.code == 0 && run.output.contains("  Image         "), "\(run)")
    }

    @Test("An image that can't be shown fails for someone who names the job, and never for a script")
    func notAnImage() async throws {
        #expect(try await bullpen("turn", "--cpu", "--", "/bin/echo").code == 0)
        try Data("moov".utf8).write(to: folder.appending(path: "shot.mov"))
        func isOneLine(_ result: Result, _ words: String) -> Bool {
            result.code == 0 && result.output.isEmpty && result.aside.contains(words)
                && result.aside.hasPrefix("Bullpen can't show ") && result.aside.hasSuffix("\n")
                && result.aside.count(where: \.isNewline) == 1
        }
        for (file, words) in [
            ("render.sh", "can't be read as an image"), ("shot.mov", "is a video"), ("none.png", "no file"),
        ] {
            let result = try await bullpen("image", file, "--job", "1")
            #expect(result.code == 1 && result.aside.contains(words), "\(result)")
            for more in [[], ["--job", "1"], ["--json"]] {
                let own = try await bullpen(all: ["image", file] + more, variables: ["BULLPEN_JOB": "1"])
                #expect(isOneLine(own, words), "\(own)")
            }
        }
        #expect(try await bullpen("image", "one.png", "--job", "99").code == 2)
        let gone = try await bullpen("image", "one.png", variables: ["BULLPEN_JOB": "99"])
        #expect(isOneLine(gone, "no job 99"), "\(gone)")
        #expect(try await bullpen("status", "1", "--json").json(JobReport.self).image == nil)

        // The same script also runs without Bullpen.
        let nowhere = try await bullpen("image", "one.png")
        #expect(isOneLine(nowhere, "--job"), "\(nowhere)")
        let none = ["BULLPEN_HOME": folder.appending(path: "none").path]
        #expect(try await bullpen("image", "one.png", "--job", "1", variables: none).code == 3)
        let alone = try await bullpen(
            "image", "one.png", variables: none.merging(["BULLPEN_JOB": "1"]) { $1 })
        #expect(isOneLine(alone, "service isn't installed"), "\(alone)")
    }

    @Test("A turn says its number when it starts the script, and only on standard error")
    func turnNumber() async throws {
        let turn = try await bullpen("turn", "--cpu", "--", "/bin/echo", "hello")
        #expect(turn.code == 0 && turn.output == "hello\n")
        #expect(turn.aside.contains("Starting job 1: /bin/echo hello\n"), "\(turn)")
    }

    @Test("A service that doesn't know images yet is called too old")
    func olderService() async throws {
        let home = folder.appending(path: "older")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let listener = try Listener(home.appending(path: "bullpend.sock").path)
        defer { listener.close() }
        let answering = Task {
            for await connection in listener.connections {
                for try await line in connection.lines {
                    try await connection.send(
                        Wire.line(refusing: Wire.id(of: line), because: Problem(.unknownAsk, "What?")))
                }
            }
        }
        defer { answering.cancel() }
        let result = try await bullpen(
            "image", "one.png", "--job", "1", variables: ["BULLPEN_HOME": home.path])
        #expect(result.code == 1 && result.aside.contains("service is too old"), "\(result)")
        let own = try await bullpen(
            "image", "one.png", variables: ["BULLPEN_HOME": home.path, "BULLPEN_JOB": "1"])
        #expect(own.code == 0 && own.aside.contains("service is too old"), "\(own)")
    }

    @Test("A stale job number doesn't let anything run, with or without the service")
    func staleJob() async throws {
        #expect(try await bullpen("settings", "in-use", "no-limits").code == 0)
        let stale = try await bullpen(
            "turn", "--cpu", "--", "/bin/echo", "ran", variables: ["BULLPEN_JOB": "77777"])
        #expect(stale.code == 0 && stale.aside.contains("Starting"), "it got a turn of its own")
        #expect(try await bullpen("status", "1", "--json").json(JobReport.self).state == .finished)
        let without = try await bullpen(
            "turn", "--", "/usr/bin/touch", "ran",
            variables: ["BULLPEN_JOB": "77777", "BULLPEN_HOME": "/tmp/bullpen-none"])
        #expect(without.code == 125)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "ran").path))
    }

    @Test("Another program with the number of a running job doesn't get to use its place")
    func foreignJob() async throws {
        async let outer = bullpen("turn", "--cpu", "--", "/bin/sleep", "4")
        for _ in 0..<100 {
            if let job = try? await bullpen("status", "1", "--json").json(JobReport.self),
                job.state == .rendering
            {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        _ = try await bullpen("turn", "--cpu", "--", "/bin/echo", variables: ["BULLPEN_JOB": "1"])
        #expect(try await bullpen("status", "2").code == 0, "it is a job of its own")
        #expect(try await outer.code == 0)
    }

    @Test("A script that takes turns inside a job goes on after the service restarted")
    func restartAroundInnerTurns() async throws {
        let bullpen = products.appending(path: "bullpen").path
        let script =
            "for i in 1 2 3; do '\(bullpen)' turn --cpu -- /bin/sh -c \"sleep 1; echo $i >> steps\"; done"
        #expect(try await self.bullpen("add", "--cpu", "--", "/bin/sh", "-c", script).code == 0)
        try await Task.sleep(for: .milliseconds(1300))
        kill(service.processIdentifier, SIGKILL)
        // Long enough for the next step to find nobody.
        try await Task.sleep(for: .seconds(2))
        let next = Process()
        try start(next)
        defer { next.terminate() }
        let steps = folder.appending(path: "steps")
        for _ in 0..<100 where (try? String(contentsOf: steps, encoding: .utf8)) != "1\n2\n3\n" {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(try String(contentsOf: steps, encoding: .utf8) == "1\n2\n3\n")
        #expect(
            try await self.bullpen("status", "2").code == 2, "they ran in the place of the job around them")
    }

    @Test(
        "A GPU step keeps the GPU while its script runs, through a restart and without its bullpen",
        arguments: [true, false])
    func stepOutlives(_ isRestart: Bool) async throws {
        // More places than other renders on this Mac could take, so the steps wait only for each other.
        #expect(try await asOwner("settings", "gpu-jobs", "8").code == 0)
        let bullpen = products.appending(path: "bullpen").path
        let step =
            "'\(bullpen)' turn --gpu -- /bin/sh -c 'echo start $0 >> steps; sleep 4; echo end $0 >> steps'"
        // The second one asks once the first one runs, however busy this Mac is.
        let order = "until [ -s steps ]; do sleep 0.1; done"
        let script = "\(step) & \(order); '\(bullpen)' turn --gpu -- /bin/sh -c 'echo next >> steps' & wait"
        #expect(
            try await self.bullpen("add", "--cpu", "--memory", "1GB", "--", "/bin/sh", "-c", script).code == 0
        )
        let steps = folder.appending(path: "steps")
        func text() -> String { (try? String(contentsOf: steps, encoding: .utf8)) ?? "" }
        for _ in 0..<600 where text().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(1500))
        let next = Process()
        defer { if next.isRunning { next.terminate() } }
        if isRestart {
            kill(service.processIdentifier, SIGKILL)
            try start(next)
        } else {
            let clients = ProcessTable.now()?.processes.filter {
                $0.arguments?.dropFirst().first == "turn" && $0.arguments?.last?.contains("start $0") == true
                    && $0.workingDirectory?.hasSuffix(folder.lastPathComponent) == true
            }
            kill(try #require(clients?.first).pid, SIGKILL)
        }
        for _ in 0..<600 where !text().contains("next") { try await Task.sleep(for: .milliseconds(100)) }
        #expect(text().split(separator: "\n").last == "next" && text().contains("end"), "\(text())")
    }

    @Test("Changing somebody else's job returns with a request, and no command answers it")
    func requests() async throws {
        #expect(
            try await bullpen("add", "--cpu", "--priority", "hold", "--name", "Shot", "--", "/bin/echo").code
                == 0)
        let asked = try await bullpen("cancel", "1", "--as", "Codex", "--why", "It uses the old scene")
        #expect(asked.code == 4 && asked.output.isEmpty)
        #expect(
            asked.aside.contains("Request 1 waits for approval") && asked.aside.contains("bullpen requests"))
        let json = try await bullpen("pause", "1", "--as", "Codex", "--json")
        #expect(json.code == 4)
        #expect(try json.json(Problem.self).request == 2)
        let list = try await bullpen("requests")
        #expect(list.output.contains("Cancel Shot?") && list.output.contains("It uses the old scene"))
        #expect(try await bullpen("status").output.contains("Codex asks: Pause Shot?"))
        for word in ["allow", "decline"] { #expect(try await bullpen(word, "1").code == 2) }
        #expect(try await bullpen("requests", "--json").json(RequestsAsk.Answer.self).open.count == 2)
        // The one it belongs to doesn't have to ask.
        #expect(try await bullpen("cancel", "1").code == 0)
        #expect(
            try await bullpen("requests").output.contains(
                "Closed, because a job it was about has started, resumed or ended"))
    }

    @Test("A script that waits for a job behind its own is told so, and doesn't wait forever")
    func circle() async throws {
        let bullpen = products.appending(path: "bullpen").path
        #expect(try await asOwner("settings", "gpu-jobs", "8").code == 0)
        let result = try await self.bullpen(
            "turn", "--gpu", "--memory", "1GB", "--", "/bin/sh", "-c",
            "'\(bullpen)' run --cpu --memory 1GB -- /bin/echo beside && '\(bullpen)' run --after $BULLPEN_JOB -- /bin/echo never; echo $?"
        )
        #expect(
            result.output.hasSuffix("7\n") && result.aside.contains("this script is part of job 1"),
            "\(result)")
    }

    @Test("A job that can never run on this Mac says so, and nobody waits for it")
    func tooBig() async throws {
        let added = try await bullpen("add", "--cpu", "--memory", "9000GB", "--", "/bin/echo")
        #expect(added.code == 0)
        let result = try await bullpen("wait", "1", "--timeout", "10s")
        #expect(result.code == 7 && result.output.contains("9,000 GB"), "\(result)")
        let turn = try await bullpen("turn", "--cpu", "--memory", "9000GB", "--", "/bin/echo", "ran")
        #expect(turn.code == 125 && turn.output.isEmpty && turn.aside.contains("9,000 GB"))
        #expect(try await bullpen("add", "--cpu", "--after", "1", "--", "/bin/echo").code == 0)
        #expect(try await bullpen("wait", "2", "--timeout", "10s").code == 7)
    }

    @Test("A turn inside a turn runs at once, in the place it has")
    func nested() async throws {
        let bullpen = products.appending(path: "bullpen").path
        let inner = try await self.bullpen(
            "turn", "--cpu", "--", "/bin/sh", "-c",
            "'\(bullpen)' turn --cpu -- echo rendered; echo $BULLPEN_JOB")
        let lines = inner.output.split(separator: "\n")
        #expect(lines.first == "rendered" && lines.count == 2)
        #expect(try await self.bullpen("status", "--json").json(StatusAsk.Answer.self).ended.count == 1)
    }

    @Test("A turn that is cancelled before it starts returns 6, so nobody takes it for a missing service")
    func cancelledBeforeStart() async throws {
        async let turn = bullpen("turn", "--cpu", "--priority", "hold", "--", "/bin/echo", "ran")
        for _ in 0..<100 where try await bullpen("status", "1").code != 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try await bullpen("cancel", "1", "--as", "Script").code == 0)
        let result = try await turn
        #expect(result.code == 6 && result.output.isEmpty)
        #expect(result.aside.contains("Cancelled before it started, so the script didn't run."))
    }

    @Test("A step of a cancelled job returns 6 and doesn't run")
    func cancelledStep() async throws {
        let bullpen = products.appending(path: "bullpen").path
        // The script outlives the signals of the cancellation for long enough to ask for a step.
        let script = """
            trap '' INT TERM; touch ready; until [ -e go ]; do sleep 0.1; done
            '\(bullpen)' turn --cpu -- /bin/echo ran; echo "code $?"
            """
        async let turn = self.bullpen("turn", "--cpu", "--", "/bin/sh", "-c", script)
        let (ready, go) = (folder.appending(path: "ready").path, folder.appending(path: "go").path)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: ready) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try await self.bullpen("cancel", "1", "--as", "Script").code == 0)
        FileManager.default.createFile(atPath: go, contents: nil)
        let result = try await turn
        #expect(result.output == "code 6\n", "\(result)")
    }

    @Test("Cancelling a turn ends what the script started too, and only then its place is free")
    func cancelledRenderer() async throws {
        let marker = "\(Int.random(in: 100_000...999_999))"
        async let turn = bullpen("turn", "--cpu", "--", "/bin/sh", "-c", "/bin/sleep \(marker); echo never")
        func renderer() -> Bool {
            ProcessTable.now()?.processes.contains { $0.arguments == ["/bin/sleep", marker] } ?? false
        }
        for _ in 0..<100 where !renderer() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(renderer())
        #expect(try await bullpen("cancel", "1", "--as", "Script").code == 0)
        let result = try await turn
        #expect(result.code != 0 && result.output.isEmpty)
        #expect(!renderer())
        #expect(try await bullpen("status", "1", "--json").json(JobReport.self).state == .cancelled)
    }

    /// Starts a turn in the background, at the head of a process group of its own. What it prints goes to `<name>.out`,
    /// and what it says itself to `<name>.aside`.
    private func startTurn(
        _ name: String, _ options: [String], _ script: String, variables: [String: String] = [:]
    ) throws -> Process {
        let turn = Process()
        turn.executableURL = products.appending(path: "bullpen")
        turn.arguments = ["turn", "--memory", "1MB"] + options + ["--", "/bin/sh", "-c", script]
        turn.environment = environment(variables)
        turn.currentDirectoryURL = folder
        for end in ["out", "aside"] {
            FileManager.default.createFile(
                atPath: folder.appending(path: "\(name).\(end)").path, contents: nil)
        }
        turn.standardOutput = FileHandle(forWritingAtPath: folder.appending(path: "\(name).out").path)
        turn.standardError = FileHandle(forWritingAtPath: folder.appending(path: "\(name).aside").path)
        try turn.run()
        return turn
    }

    private func text(_ file: String) -> String {
        (try? String(contentsOf: folder.appending(path: file), encoding: .utf8)) ?? ""
    }

    private func wait(
        _ what: Comment, seconds: Double = 20, until isSo: () async throws -> Bool
    ) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while try await !isSo() {
            try #require(ContinuousClock.now < end, what)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A program that only SIGINT and SIGKILL end. It writes its number to the file `helper`.
    private static let helper = """
        /usr/bin/perl -e '$SIG{TERM} = $SIG{HUP} = "IGNORE"; $SIG{INT} = "DEFAULT"; open(F, ">", "helper.new"); \
        print F $$; close(F); rename("helper.new", "helper"); exec("/bin/sleep", "100")'
        """
    private func helper() async throws -> ProcessIdentity {
        try await wait("The helper didn't start") { !text("helper").isEmpty }
        return try #require(Int32(text("helper")).flatMap { ProcessTable.identity(of: $0) })
    }
    private func isRunning(_ program: ProcessIdentity) -> Bool {
        ProcessTable.identity(of: program.pid) == program
    }

    enum Target: CaseIterable { case turn, step, groupWithStep }

    @Test("A turn that is told to end stops what its script leaves behind, and only then its place is free")
    func toldToEnd() async throws {
        // At the same time, each with a service of its own, because most of it is waiting.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for target in Target.allCases {
                group.addTask { try await EndToEndTests().tellToEnd(target) }
            }
            group.addTask { try await EndToEndTests().tellTwice() }
            group.addTask { try await EndToEndTests().leaveInPeace() }
            try await group.waitForAll()
        }
    }

    /// The next GPU job starts only once the helper is gone.
    private func tellToEnd(_ target: Target) async throws {
        let bullpen = products.appending(path: "bullpen").path
        try Data("\(Self.helper) & wait\n".utf8).write(to: folder.appending(path: "leave.sh"))
        // The service looks every 3 seconds who still runs. For the step it has to find this `turn` then.
        let grace = target == .groupWithStep ? 6 : 1
        let first = try startTurn(
            "first", [target == .turn ? "--gpu" : "--cpu"],
            target == .turn
                ? ". ./leave.sh"
                : """
                '\(bullpen)' turn --gpu -- /bin/sh leave.sh & echo $! > step; wait $!; echo "code $?"
                '\(bullpen)' turn --gpu -- /bin/echo later
                """, variables: ["BULLPEN_TEST_GRACE": "\(grace)"])
        let helper = try await helper()
        defer { if isRunning(helper) { kill(helper.pid, SIGKILL) } }
        let next = try startTurn(
            "next", ["--gpu"], "kill -0 \(helper.pid) 2>/dev/null && echo beside || echo alone")
        // A signal to the group can end the script first, so the helper has to be seen before.
        try await Task.sleep(for: .seconds(target == .groupWithStep ? 2.5 : 1))
        #expect(next.isRunning && text("next.out").isEmpty)
        switch target {
        case .turn: for signal in [SIGTERM, SIGHUP] { kill(first.processIdentifier, signal) }
        case .step: kill(try #require(Int32(text("step").dropLast())), SIGTERM)
        case .groupWithStep:
            try #require(getpgid(first.processIdentifier) == first.processIdentifier)
            kill(-first.processIdentifier, SIGTERM)
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(isRunning(helper) && first.isRunning, "\(target): it has a moment to end on its own")
        try await wait("The turns didn't end") { !first.isRunning && !next.isRunning }
        #expect(!isRunning(helper), "\(target)")
        #expect(text("next.out") == "alone\n", "\(target)")
        #expect(text("first.aside").contains("Bullpen stops them in \(grace) s"), "\(text("first.aside"))")
        if target == .step {
            #expect(first.terminationStatus == 0 && text("first.out") == "code 143\nlater\n")
        } else {
            #expect(first.terminationReason == .uncaughtSignal)
            #expect([SIGTERM, SIGHUP].contains(first.terminationStatus))
        }
    }

    /// The place outlasts a restart of the service. A cancellation or another signal cuts the wait for a helper short.
    private func tellTwice() async throws {
        let first = try startTurn(
            "first", ["--cpu"], "\(Self.helper) & wait", variables: ["BULLPEN_TEST_GRACE": "60"])
        let helper = try await helper()
        defer { if isRunning(helper) { kill(helper.pid, SIGKILL) } }
        try FileManager.default.removeItem(at: folder.appending(path: "helper"))
        let second = try startTurn(
            "second", ["--cpu"], "\(Self.helper) & wait", variables: ["BULLPEN_TEST_GRACE": "60"])
        let other = try await self.helper()
        defer { if isRunning(other) { kill(other.pid, SIGKILL) } }
        try await Task.sleep(for: .milliseconds(500))
        for turn in [first, second] { kill(turn.processIdentifier, SIGTERM) }
        try await Task.sleep(for: .seconds(1))
        kill(service.processIdentifier, SIGKILL)
        let next = Process()
        try start(next)
        defer { next.terminate() }
        // Longer than a service waits for word about a script that is gone.
        try await Task.sleep(for: .seconds(7))
        for job in ["1", "2"] {
            #expect(try await bullpen("status", job, "--json").json(JobReport.self).state == .rendering)
        }
        #expect(isRunning(helper) && isRunning(other))
        #expect(try await bullpen("cancel", "1", "--as", "Script").code == 0)
        kill(second.processIdentifier, SIGTERM)
        try await wait("The turns didn't end", seconds: 8) { !first.isRunning && !second.isRunning }
        #expect(!isRunning(helper) && !isRunning(other))
        #expect(try await bullpen("status", "1", "--json").json(JobReport.self).state == .cancelled)
        #expect(try await bullpen("status", "2", "--json").json(JobReport.self).state == .failed)
    }

    /// A script may take its time after the signal, and one whose turn wasn't told to end may leave something running.
    private func leaveInPeace() async throws {
        let patient = try startTurn(
            "patient", ["--cpu"], "trap 'echo told' TERM; (sleep 3; echo rendered) & wait; wait; exit 3")
        let generous = try startTurn("generous", ["--cpu"], "\(Self.helper) & sleep 1; exit 4")
        let helper = try await helper()
        defer { kill(helper.pid, SIGKILL) }
        try await Task.sleep(for: .milliseconds(500))
        kill(patient.processIdentifier, SIGTERM)
        try await wait("The turns didn't end") { !patient.isRunning && !generous.isRunning }
        #expect(patient.terminationStatus == 3 && text("patient.out") == "told\nrendered\n")
        #expect(generous.terminationStatus == 4 && isRunning(helper))
        #expect(!(text("patient.aside") + text("generous.aside")).contains("still running"))
    }

    @Test("A script goes on while the service restarts, and its end is still on record")
    func restartDuringTurn() async throws {
        async let turn = bullpen("turn", "--cpu", "--", "/bin/sh", "-c", "sleep 5; exit 3")
        for _ in 0..<100 {
            if let job = try? await bullpen("status", "1", "--json").json(JobReport.self),
                job.state == .rendering
            {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(500))
        kill(service.processIdentifier, SIGKILL)
        try await Task.sleep(for: .milliseconds(200))
        let next = Process()
        try start(next)
        defer { next.terminate() }
        try await Task.sleep(for: .seconds(1))
        #expect(try await bullpen("status", "1", "--json").json(JobReport.self).state == .rendering)
        #expect(try await turn.code == 3)
        try await Task.sleep(for: .milliseconds(500))
        let end = try await bullpen("status", "1", "--json").json(JobReport.self)
        #expect(end.state == .failed && end.reason == "The script ended with code 3")
    }

    @Test("A paused script stays at its checkpoint while the service restarts, until it is resumed")
    func restartAtCheckpoint() async throws {
        let bullpen = products.appending(path: "bullpen").path
        let steps = folder.appending(path: "steps")
        func text() -> String { (try? String(contentsOf: steps, encoding: .utf8)) ?? "" }
        let script =
            "for i in 1 2 3 4; do echo $i >> steps; sleep 1; '\(bullpen)' checkpoint || exit 9; done; echo end >> steps"
        async let turn = self.bullpen("turn", "--cpu", "--", "/bin/sh", "-c", script)
        for _ in 0..<100 where !text().contains("2") { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try await self.bullpen("pause", "1").code == 0)
        for _ in 0..<50
        where try await self.bullpen("status", "1", "--json").json(JobReport.self).state != .paused {
            try await Task.sleep(for: .milliseconds(100))
        }
        let before = text()
        kill(service.processIdentifier, SIGKILL)
        try await Task.sleep(for: .seconds(2))
        let next = Process()
        try start(next)
        defer { next.terminate() }
        try await Task.sleep(for: .seconds(4))
        #expect(text() == before && !before.contains("end"), "\(text())")
        #expect(try await self.bullpen("status", "1", "--json").json(JobReport.self).state == .paused)
        #expect(try await self.bullpen("resume", "1").code == 0)
        #expect(try await turn.code == 0)
        #expect(text() == "1\n2\n3\n4\nend\n")
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await self.bullpen("status", "1", "--json").json(JobReport.self).state == .finished)
    }

    @Test("A script that ends while nobody looks gives its place back, and isn't taken for finished")
    func lostTurn() async throws {
        let turn = Process()
        turn.executableURL = products.appending(path: "bullpen")
        turn.arguments = ["turn", "--cpu", "--", "/bin/sleep", "60"]
        turn.environment = environment()
        turn.standardError = FileHandle.nullDevice
        try turn.run()
        var script: Int32?
        for _ in 0..<100 where script == nil {
            try await Task.sleep(for: .milliseconds(100))
            script = ProcessTable.now()?.descendants(of: turn.processIdentifier).map(\.identity.pid)
                .first { $0 != turn.processIdentifier }
        }
        try await Task.sleep(for: .milliseconds(500))
        kill(service.processIdentifier, SIGKILL)
        kill(turn.processIdentifier, SIGKILL)
        kill(try #require(script), SIGKILL)
        let next = Process()
        try start(next)
        defer { next.terminate() }
        try await Task.sleep(for: .seconds(1))
        let result = try await bullpen("wait", "1", "--timeout", "30s")
        #expect(result.code == 1 && result.output.contains("its result isn't known"), "\(result)")
    }

    @Test("Frames from an earlier render aren't taken for the one that runs now")
    func watchOldFrames() async throws {
        let shot = folder.appending(path: "shot").path
        try FileManager.default.createDirectory(atPath: shot, withIntermediateDirectories: true)
        for frame in 1...2 {
            try FileManager.default.copyItem(
                atPath: folder.appending(path: "one.png").path, toPath: "\(shot)/\(frame).png")
        }
        let old = try await bullpen("watch", "shot", "--frames", "1-2")
        let read = try String(contentsOfFile: home + "/whole-files.json", encoding: .utf8)
        #expect(read.contains("1.png") && read.contains("2.png"), "the next call doesn't read them again")
        #expect(
            old.code == 1 && old.output.contains("were already there") && !old.output.contains("Completed"))
        #expect(old.output.contains("bullpen watch shot --frames 1-2 --since 2h"))
        // The render has replaced its first frame already, and the other one is from long ago.
        try FileManager.default.setAttributes(
            [.modificationDate: Date() - 86_400], ofItemAtPath: "\(shot)/2.png")
        async let new = bullpen("watch", "shot", "--frames", "1-2", "--since", "1h")
        try await Task.sleep(for: .seconds(1))
        for frame in 2...2 {
            #expect(try await bullpen("turn", "--cpu", "--", "./render.sh", "\(frame)", shot).code == 0)
        }
        let end = try await new
        #expect(end.code == 0 && end.output.contains("Completed."))
    }

    @Test("A command whose reader has left ends like any other, and says nothing about it")
    func closedPipe() async throws {
        let bullpen = products.appending(path: "bullpen").path
        #expect(
            try await self.bullpen(
                "run", "--cpu", "--name", "loud", "--", "/bin/sh", "-c", "yes | head -200000"
            ).code == 0)
        for command in ["log 1 --output", "log 1 --follow", "status"] {
            let result = try await self.bullpen(
                "turn", "--cpu", "--", "/bin/bash", "-c",
                "'\(bullpen)' \(command) | true; exit ${PIPESTATUS[0]}")
            #expect([0, 128 + SIGPIPE].contains(result.code), "\(command)")
            #expect(!result.aside.contains("rror"), "\(result.aside)")
        }
    }

    @Test("A saved draft holds nothing private in the text that goes into the issue")
    func draft() async throws {
        let saved = try await bullpen(
            "feedback", "--title", "Opened /Volumes/Big Disk/one shot/a 3.blend", "--tried",
            "Ran blender -b a.blend -a",
            "--missing", "API_KEY=abc for each job", "--as", "Somebody at a studio")
        #expect(saved.code == 0 && saved.output.contains("3 private details"))
        let draft = try await bullpen("feedback", "1").output
        for word in ["Volumes", "Disk", "shot", "blend", "abc", "studio"] {
            #expect(!draft.contains(word), "\(word) in \(draft)")
        }
        #expect(draft.contains("Another agent"))
    }

    @Test("Every JSON answer names the version of its format")
    func versions() async throws {
        struct Version: Decodable { let v: ProtocolVersion }
        for command in [
            ["status"], ["settings"], ["settings", "retries"], ["mac"], ["feedback"],
            ["watch", ".", "--once"], ["service"], ["agents"], ["presets"], ["plugins"], ["find", "x"],
            ["requests"], ["space"],
        ] {
            let result = try await bullpen(all: command + ["--json"])
            #expect(try result.json(Version.self).v == .current, "\(command)")
        }
    }

    @Test("Every finished frame arrives in the second folder too, and the job says how many")
    func copies() async throws {
        #expect(
            try await bullpen(
                "add", "--cpu", "--memory", "1MB", "--frames", "1-3", "--to", "out", "--copy-to",
                "second/shot", "--",
                "./render.sh", "{frame}", "{into}"
            ).code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        let second = folder.appending(path: "second/shot").path
        for _ in 0..<100 where try await !bullpen("show", "1").output.contains("3 checked in") {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: second).sorted() == [
                "1.png", "2.png", "3.png",
            ])
        let report = try await bullpen("show", "1", "--json").json(JobReport.self)
        #expect(report.details?.copies?.frames == 3 && report.details?.copies?.framesLeft == 0)
        #expect(report.details?.bytes ?? 0 > 0)
        let same = try await bullpen(
            "add", "--frames", "1", "--to", "out", "--copy-to", "out/", "--", "./render.sh", "{frame}",
            "{into}")
        #expect(same.code == 2 && same.aside.contains("different folder"), "\(same.aside)")
    }

    @Test("Checking a folder names what somebody should look at, changes nothing, and needs no service")
    func check() async throws {
        let shot = folder.appending(path: "shot")
        try FileManager.default.createDirectory(at: shot, withIntermediateDirectories: true)
        let picture = "/System/Library/CoreServices/DefaultDesktop.heic"
        for frame in 1...6 {
            let sips = Process()
            sips.executableURL = URL(filePath: "/usr/bin/sips")
            sips.arguments = ["-s", "format", "png", "-Z", frame == 4 ? "32" : "64", picture, "--out"]
            sips.arguments! += [shot.appending(path: "a_000\(frame).png").path]
            (sips.standardOutput, sips.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
            try sips.run()
            sips.waitUntilExit()
        }
        let nowhere = ["BULLPEN_HOME": "/tmp/bullpen-none"]
        let whole = try await bullpen("check", "shot", "--json", variables: nowhere)
        let report = try whole.json(CheckCommand.Report.self)
        #expect(whole.code == 1 && report.sequences.map(\.name) == ["a_####.png"])
        #expect(report.sequences[0].found.map(\.frame) == [4])
        #expect(report.sequences[0].found[0].flags.map(\.kind) == [.wrongSize])
        let cut = shot.appending(path: "a_0002.png")
        let data = try Data(contentsOf: cut)
        try data.prefix(data.count / 2).write(to: cut)
        try FileManager.default.removeItem(at: shot.appending(path: "a_0005.png"))
        let text = try await bullpen("check", "shot", variables: nowhere)
        #expect(text.code == 1 && text.output.contains("5 frames") && text.output.contains("3 without flags"))
        #expect(text.output.contains("Damaged file") && text.output.contains("Incomplete"), "\(text.output)")
        #expect(text.output.contains("Not there"))
        for frame in [2, 4] {
            try FileManager.default.removeItem(at: shot.appending(path: "a_000\(frame).png"))
        }
        // Nothing is wrong with the others, but three are missing in between.
        let gaps = try await bullpen("check", "shot", variables: nowhere)
        #expect(gaps.code == 1 && gaps.output.contains("3 without flags") && gaps.output.contains("2,4-5"))
        try FileManager.default.moveItem(
            at: shot.appending(path: "a_0006.png"), to: shot.appending(path: "a_0005.png"))
        // Not a frame number.
        try Data("x".utf8).write(to: shot.appending(path: "b_9223372036854775807.png"))
        #expect(try await bullpen("check", "shot", variables: nowhere).code == 0, "every second frame")
        #expect(try await bullpen("check", "nothing", variables: nowhere).aside.contains("can't be opened"))
    }

    @Test("An earlier job can be added again with changes, and keeps its variables")
    func again() async throws {
        let command = ["--", "sh", "-c", "echo \"$TOKEN\" > \"$2/$1.txt\"; cp one.png \"$2/$1.png\"", "x"]
        let added = try await bullpen(
            all: ["add", "--frames", "1-3", "--to", "one", "--env", "TOKEN"] + command + [
                "{frame}", "{into}",
            ],
            variables: ["TOKEN": "secret"])
        #expect(added.code == 0, "\(added.aside)")
        #expect(try await bullpen("wait", "1", "--timeout", "1m").code == 0)
        let one = folder.appending(path: "one").resolvingSymlinksInPath()
        func next() async throws -> String? {
            let client = try Client(path: BullpenHome(environment: ["BULLPEN_HOME": home]).socket)
            return try await client.ask(ShowAsk(job: JobID(1), again: true)).again?.nextFolder
        }
        #expect(try await next()?.hasSuffix("/one_v001") == true)
        try FileManager.default.moveItem(at: one, to: folder.appending(path: "elsewhere"))
        #expect(try await next() == nil, "its frames aren't there any more")
        let again = try await bullpen("again", "1", "--frames", "2", "--to", "two")
        #expect(again.code == 0 && again.output.contains("Added job 2."), "\(again.aside)")
        #expect(again.output.contains("The output folder is ") && again.output.contains("/two."))
        #expect(try await bullpen("wait", "2", "--timeout", "1m").code == 0)
        #expect(
            try String(contentsOf: folder.appending(path: "two/2.txt"), encoding: .utf8) == "secret\n")
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "two/1.png").path))
        #expect(!(try await bullpen("show", "2", "--json")).output.contains("secret"))
        // A job that hasn't ended needs its folder for itself.
        let copied = ["add", "--frames", "1", "--to", "held", "--copy-to", "copies", "--priority", "hold"]
        #expect(try await bullpen(all: copied + command + ["{frame}", "{into}"]).code == 0)
        let same = try await bullpen("again", "3", "--frames", "2")
        #expect(same.code == 1 && same.aside.contains("Job 3 hasn't ended"), "\(same.aside)")
        #expect(same.aside.contains("bullpen again 3 --frames 2 --to ") && same.aside.contains("/held_v001"))
        let apart = try await bullpen("again", "3", "--to", "held_v001")
        #expect(apart.code == 0 && apart.output.contains("/copies_v001."), "\(apart.aside)")
        for job in ["3", "4"] { #expect(try await bullpen("cancel", job).code == 0) }
        let refused = try await bullpen("again", "1", "--as", "Codex")
        #expect(refused.code == 4 && refused.aside.contains("can submit it again"), "\(refused.aside)")
        #expect(try await bullpen("turn", "--", "true").code == 0)
        let turn = try await bullpen("again", "5")
        #expect(turn.code == 1 && turn.aside.contains("only that terminal can start it again"))
    }

    @Test(
        "Only the chosen frames render again, the version before is kept, and a try that fails changes nothing"
    )
    func rerender() async throws {
        let out = folder.appending(path: "out")
        func made() throws -> [String: Date] {
            let names = try FileManager.default.contentsOfDirectory(atPath: out.path).filter {
                !$0.hasPrefix(".")
            }
            return try Dictionary(
                uniqueKeysWithValues: names.map {
                    let file = try FileManager.default.attributesOfItem(atPath: out.appending(path: $0).path)
                    return ($0, file[.modificationDate] as! Date)
                })
        }
        #expect(
            try await bullpen(
                "add", "--cpu", "--memory", "1MB", "--frames", "1-5", "--to", "out", "--", "./render.sh",
                "{frame}",
                "{into}"
            ).code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        let before = try made()
        #expect(before.count == 5)
        try await Task.sleep(for: .milliseconds(1100))
        #expect(try await bullpen("mark", "1", "2,4").output.contains("marked 2,4"))
        #expect(try await bullpen("mark", out.path, "4", "--off").output.contains("marked 2"))
        #expect(try await bullpen("mark", "1", "3", "--as", "Codex").code == 4)
        #expect(try await bullpen("mark", "1", "3").code == 0)
        let again = try await bullpen("rerender", "1", "--marked")
        #expect(
            again.code == 0 && again.output.contains("Frames 2-3 will be re-rendered"),
            "\(again.output)\(again.aside)")
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        let two = try made()
        #expect(two.keys.sorted() == before.keys.sorted())
        #expect(before.keys.filter { before[$0] != two[$0] }.sorted() == ["2.png", "3.png"])
        #expect(try await bullpen("mark", "1").output.contains("no frames are marked"))
        #expect(try await bullpen("show", "1").output.contains("5 of 5"))
        // Another job renders more of the shot. A folder means the job that has the chosen frames.
        #expect(
            try await bullpen(
                "add", "--cpu", "--memory", "1MB", "--frames", "6-7", "--to", "out", "--", "./render.sh",
                "{frame}",
                "{into}"
            ).code == 0)
        #expect(try await bullpen("wait", "2", "--timeout", "30s").code == 0)
        #expect(try await bullpen("rerender", out.path, "1").code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        let after = try made()
        #expect(after.count == 7 && after["1.png"] != before["1.png"])

        // From now on, the program fails.
        try "#!/bin/sh\nexit 3\n".write(
            to: folder.appending(path: "render.sh"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: folder.appending(path: "render.sh").path)
        #expect(try await bullpen("rerender", out.path + "/", "5").code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 1, "the new version doesn't work")
        #expect(try made() == after)
        #expect(try await bullpen("log", "1").output.contains("The previous version of frame 5 is kept"))
        #expect(try await bullpen("show", "1").output.contains("5 of 5"))

        #expect(try await bullpen("rerender", "1", "9").aside.contains("has no finished frame 9"))
        #expect(try await bullpen("mark", "1", "4,9").aside.contains("has no finished frame 9"))
        #expect(try await bullpen("rerender", "1").code == 2)
        #expect(
            try await bullpen("rerender", "/nowhere", "1").aside.contains(
                "Bullpen didn't render into /nowhere"))
        let asked = try await bullpen("rerender", "1", "1", "--as", "Codex", "--why", "The sky is wrong")
        #expect(asked.code == 4)
        #expect(try await bullpen("requests").output.contains("again?"))
    }

    @Test(
        "When a job ends, its command runs once and knows what became of the job, also when it is cancelled")
    func afterwards() async throws {
        try "#!/bin/sh\necho \"$1|$2|$BULLPEN_STATE|$BULLPEN_JOB|$(basename $BULLPEN_FOLDER)\" >> ended.txt\n"
            .write(
                to: folder.appending(path: "done.sh"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: folder.appending(path: "done.sh").path)
        let add = [
            "add", "--cpu", "--memory", "1MB", "--frames", "1-2", "--to", "out", "--name", "two words",
        ]
        let script = ["--then", "./done.sh {name} {state}", "--", "./render.sh", "{frame}", "{into}"]
        #expect(try await bullpen(all: add + script).code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        func ended() -> [String] {
            let text = try? String(contentsOf: folder.appending(path: "ended.txt"), encoding: .utf8)
            return text?.split(separator: "\n").map(String.init) ?? []
        }
        try await until("it ran") { ended().count == 1 }
        #expect(ended() == ["two words|finished|finished|1|out"])
        #expect(try await bullpen("show", "1").output.contains("./done.sh"))
        try await until("the log says so") {
            try await bullpen("log", "1").output.contains("done.sh is done")
        }
        // Rendered again, it ends again. One that never began has nothing to finish.
        #expect(try await bullpen("rerender", "1", "2").code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        #expect(try await bullpen(all: add + ["--priority", "hold"] + script).code == 0)
        #expect(try await bullpen("cancel", "2").code == 0)
        try await until("it ran again") { ended().count == 2 }
        try await Task.sleep(for: .seconds(3))
        #expect(ended().count == 2)
        let missing = try await bullpen(
            "add", "--cpu", "--memory", "1MB", "--then", "./none.sh", "--", "/bin/echo", "x")
        let warning =
            "The command for the end of the job needs /private\(folder.path)/none.sh, which doesn't exist. It won't run unless that changes before the job ends"
        #expect(missing.code == 0 && missing.output.contains(warning), "\(missing)")
        let followed = try await bullpen("run", "--cpu", "--then", "./none.sh", "--", "/bin/echo", "x")
        #expect(followed.code == 0 && followed.output.contains(warning), "\(followed)")
        try await until("it says why") {
            try await bullpen("log", "3").output.contains("The command for the end of the job didn't run")
        }
    }

    @Test("A new version is shown when somebody asks, and a copy that was built from source stays as it is")
    func update() async throws {
        let none = try await bullpen("update")
        #expect(none.code == 1 && none.output.contains("The update check failed"), "\(none.output)")
        try FileManager.default.createDirectory(
            at: folder.appending(path: "feed"), withIntermediateDirectories: true)
        try Data(
            #"""
            {"tag_name": "v99.0.0", "html_url": "https://github.com/kdeggs/bullpen/releases/tag/v99.0.0",
             "body": "- Something new", "assets": [{"name": "Bullpen-99.0.0.zip", "size": 9,
             "browser_download_url": "https://github.com/kdeggs/bullpen/x.zip"}]}
            """#.utf8
        ).write(to: folder.appending(path: "feed/latest"))
        let found = try await bullpen("update")
        #expect(
            found.code == 0
                && found.output.contains("Version 99.0.0 is available. This copy was built from source"))
        #expect(found.output.contains("git pull && make install"))
        let report = try await bullpen("update", "--json").json(UpdateReport.self)
        #expect(report.isBuiltFromSource && report.newest?.changes == ["Something new"] && !report.looksDaily)
        #expect(try await bullpen("update", "--install").code == 1)
        #expect(try await bullpen("update", "--install", "--json").aside.contains("built from source"))
        #expect(try await bullpen("update", "--cancel").code != 0)
        #expect(try await bullpen("update", "--why", "x").code == 2)
        #expect(
            try await bullpen("settings", "look-for-updates", "on").code == 4, "only the owner decides that")
        #expect(try await bullpen("settings", "look-for-updates", "off").code == 0)
        #expect(try await bullpen("settings", "look-for-updates", "maybe").code == 4)
        #expect(
            try await bullpen("service", "log").output == "The service hasn't written any messages yet.\n")
    }

    private func until(_ what: String, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("\(what): it never happened")
    }

    @Test("Frames go to the usual place if a job names no folder, each version in a folder of its own")
    func usualPlace() async throws {
        let script = ["--", "./render.sh", "{frame}", "{into}"]
        let add = ["add", "--cpu", "--memory", "1MB", "--frames", "1", "--name", "shot"]
        #expect(try await bullpen(all: add + script).aside.contains("needs an output folder"))
        #expect(try await bullpen("settings", "frames-go-to", "project").code == 0)
        #expect(try await bullpen("settings", "folder-names", "name-version").code == 0)
        for number in 1...2 {
            let report = try await bullpen(all: add + ["--json"] + script).json(JobReport.self)
            #expect(report.folder?.hasSuffix("/Renders/shot_v00\(number)") == true, "\(report.folder ?? "")")
        }
        #expect(try await bullpen("wait", "2", "--timeout", "30s").code == 0)
        #expect(
            FileManager.default.fileExists(atPath: folder.appending(path: "Renders/shot_v002/1.png").path))
        // What a job says itself counts more.
        let own = try await bullpen(all: add + ["--to", "mine", "--json"] + script).json(JobReport.self)
        #expect(own.folder?.hasSuffix("/mine") == true)
        #expect(try await bullpen("settings", "frames-go-to", "somewhere").code == 2)
    }

    @Test("Videos come from any folder of frames, without the service, and every mistake is named")
    func export() async throws {
        let shot = folder.appending(path: "shot")
        try FileManager.default.createDirectory(at: shot, withIntermediateDirectories: true)
        let picture = "/System/Library/CoreServices/DefaultDesktop.heic"
        let sips = Process()
        sips.executableURL = URL(filePath: "/usr/bin/sips")
        sips.arguments = [
            "-s", "format", "png", "-z", "90", "160", picture, "--out", shot.path + "/a_0001.png",
        ]
        (sips.standardOutput, sips.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try sips.run()
        sips.waitUntilExit()
        for frame in [2, 3, 5, 6] {
            try FileManager.default.copyItem(
                at: shot.appending(path: "a_0001.png"), to: shot.appending(path: "a_000\(frame).png"))
        }
        let nowhere = ["BULLPEN_HOME": "/tmp/bullpen-none"]
        func export(_ words: String...) async throws -> Result {
            try await bullpen(all: ["export", "shot"] + words, variables: nowhere)
        }
        #expect(try await export().aside.contains("--fps 24"))
        #expect(try await export("--fps", "24").aside.contains("Frame 4 is missing"))
        #expect(try await export("--fps", "24", "--format", "avi").code == 2)
        #expect(try await export("--fps", "24", "--audio", "shot/a_0001.png").aside.contains("has no audio"))
        let done = try await export("--fps", "24", "--missing", "repeat", "--format", "h264, prores:720p")
        #expect(done.code == 0 && done.output.contains("filled by repeats: 4"), "\(done.aside)")
        #expect(
            done.output.contains("H.264, 160 × 90, 6 frames, 0.2 s") && done.output.contains("1280 × 720"))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "shot-prores-720p.mov").path))
        #expect(try await export("--fps", "24", "--frames", "1-3").aside.contains("already exists"))
        let made = try await export(
            "--fps", "24", "--frames", "1-3", "--to", "videos", "--name", "x", "--json")
        #expect(
            made.output.contains("\"frames\" : 3") && made.output.contains("\"videos\""), "\(made.output)")
        let whole = try Data(contentsOf: shot.appending(path: "a_0003.png"))
        try whole.prefix(whole.count / 2).write(to: shot.appending(path: "a_0003.png"))
        #expect(
            try await export("--fps", "24", "--missing", "repeat", "--name", "y").aside.contains(
                "a_0003.png is incomplete"))
        try Data("x".utf8).write(to: shot.appending(path: "b_0001.png"))
        #expect(try await export("--fps", "24").aside.contains("--sequence"))
    }

    @Test("A preset is saved once and used by name")
    func presets() async throws {
        #expect(try await bullpen("presets").output.hasPrefix("No presets yet."))
        #expect(
            try await bullpen("presets", "save", "Two each", "--frames", "1-2", "--to", "out", "--cpu").code
                == 0)
        #expect(
            try await bullpen("presets").output == "Two each\n  --frames 1-2 --to out --cpu\n")
        let add = try await bullpen(
            "add", "--preset", "two EACH", "--priority", "hold", "--json", "--", "./render.sh", "{frame}",
            "{into}")
        #expect(try add.json(JobReport.self).framesTotal == 2, "\(add.aside)")
        let wrong = try await bullpen("add", "--preset", "none", "--", "/bin/echo")
        #expect(wrong.code == 2 && wrong.aside.contains("There is Two each"), "\(wrong.aside)")
        #expect(try await bullpen("presets", "delete", "two each").code == 0)
        #expect(try await bullpen("presets", "delete", "two each").code == 2)
    }

    /// Runs the command in a terminal of its own, as the person who owns this Mac does.
    private func asOwner(_ arguments: String...) async throws -> Result {
        let (environment, folder) = (environment(), folder)
        return try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(
                    with: Swift.Result {
                        let (process, output) = (Process(), Pipe())
                        process.executableURL = URL(filePath: "/usr/bin/script")
                        process.arguments =
                            ["-q", "/dev/null", products.appending(path: "bullpen").path] + arguments
                        process.environment = environment
                        process.currentDirectoryURL = folder
                        process.standardInput = FileHandle.nullDevice
                        process.standardOutput = output
                        try process.run()
                        let text = try output.fileHandleForReading.readToEnd() ?? Data()
                        process.waitUntilExit()
                        return Result(
                            code: process.terminationStatus, output: String(decoding: text, as: UTF8.self),
                            aside: "")
                    })
            }
        }
    }

    private static let sample = URL(filePath: #filePath).appending(path: "../../../Programs/sample")
        .standardized

    private func saveScene(last: Int, seconds: Double) throws {
        try Data(
            #"{"width": 32, "height": 18, "last": \#(last), "seconds": \#(seconds), "folder": "ball"}"#.utf8
        ).write(to: folder.appending(path: "scene.json"))
    }

    private func pictures(in name: String) throws -> [String: Date] {
        let out = folder.appending(path: name)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []
        return try Dictionary(
            uniqueKeysWithValues: names.filter { !$0.hasPrefix(".") }.map {
                let file = try FileManager.default.attributesOfItem(atPath: out.appending(path: $0).path)
                return ($0, file[.modificationDate] as! Date)
            })
    }

    @Test(
        "A plug-in from outside gives its program frames, progress, a pause, resume and single frames again")
    func plugin() async throws {
        try saveScene(last: 5, seconds: 0.8)
        let whole = try await bullpen("add", "--cpu", "--frames", "1-3", "--", "sampler", "scene.json")
        #expect(whole.code == 2 && whole.aside.contains("runs as one command"), "\(whole.aside)")

        #expect(try await bullpen("plugins").output.hasPrefix("No plug-ins yet."))
        let agent = try await bullpen("plugins", "add", Self.sample.path, "--as", "Codex")
        #expect(agent.code == 4 && agent.aside.contains("only they can add it"), "\(agent.aside)")
        let added = try await asOwner("plugins", "add", Self.sample.path)
        #expect(added.code == 0 && added.output.contains("Added Sample 1.0."), "\(added.output)")
        let list = try await bullpen("plugins", "--json").json(PluginsAsk.Answer.self).plugins
        #expect(list.map(\.name) == ["Sample"] && list.first?.programs == ["sampler"])

        // Everything else comes from the plug-in: which frames there are, where they go, and that it needs no GPU.
        let add = try await bullpen("add", "--memory", "1MB", "--json", "--", "sampler", "scene.json")
        #expect(add.code == 0, "\(add.aside)")
        func report() async throws -> JobReport {
            try await bullpen("show", "1", "--json").json(JobReport.self)
        }
        var progress: JobReport.Details.Current?
        for _ in 0..<200 where progress == nil {
            let now = try await report()
            if now.framesDone ?? 0 >= 1, now.details?.current?.sample != nil {
                progress = now.details?.current
            } else {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(progress?.samples == 8)
        #expect(try await bullpen("pause", "1").code == 0)
        let paused = try await bullpen("wait", "1", "--timeout", "20s")
        #expect(paused.code == 7, "\(paused.output)")
        let half = try await report()
        let before = try pictures(in: "ball")
        #expect(half.program == "Sampler 1.0" && half.workload == .cpu && half.framesTotal == 5)
        #expect((1..<5).contains(before.count) && half.framesDone == before.count)

        #expect(try await bullpen("resume", "1").code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        let after = try pictures(in: "ball")
        #expect(after.keys.sorted() == (1...5).map { "000\($0).png" })
        #expect(before.allSatisfy { after[$0.key] == $0.value }, "finished frames didn't render again")

        try await Task.sleep(for: .milliseconds(1100))
        #expect(try await bullpen("rerender", "1", "2").code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        let again = try pictures(in: "ball")
        #expect(again.keys.filter { again[$0] != after[$0] } == ["0002.png"])

        #expect(try await bullpen("plugins", "remove", "Sample").code == 4)
        #expect(try await asOwner("plugins", "remove", "sample").code == 0)
        #expect(try await bullpen("plugins").output.hasPrefix("No plug-ins yet."))
        // It rendered frame by frame, and it still does once the plug-in is back.
        #expect(try await bullpen("rerender", "1", "3").code == 0)
        let missing = try await bullpen("wait", "1", "--timeout", "3s")
        #expect(missing.output.contains("The plug-in Sample isn't installed"), "\(missing.output)")
        #expect(try await asOwner("plugins", "add", Self.sample.path).code == 0)
        #expect(
            try await bullpen("wait", "1", "--timeout", "20s").code == 0, "it doesn't wait for the next look")
        #expect(try pictures(in: "ball")["0003.png"] != again["0003.png"])
    }

    @Test(
        "A quick job runs between two frames of a plug-in, whose program finishes its frame without the service"
    )
    func pluginShares() async throws {
        try saveScene(last: 9000, seconds: 1)
        #expect(try await asOwner("plugins", "add", Self.sample.path).code == 0)
        // As many places as other renders on this Mac take, and one for these two.
        let rendering = try await bullpen("mac", "--json").json(MacReport.self).rendering.count
        try #require(rendering < 8)
        #expect(try await asOwner("settings", "gpu-jobs", "\(rendering + 1)").code == 0)
        func add(_ estimate: String, _ command: String...) async throws -> Int32 {
            try await bullpen(
                all: ["add", "--memory", "1MB", "--gpu", "--estimate", estimate, "--"] + command
            ).code
        }
        func hasFrames(_ count: Int) async throws -> Bool {
            for _ in 0..<200 {
                if try pictures(in: "ball").count >= count { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }
        #expect(try await add("3h", "sampler", "scene.json") == 0)
        #expect(try await hasFrames(2))
        #expect(try await add("2s", "/bin/echo", "quick") == 0)
        #expect(try await bullpen("wait", "2", "--timeout", "30s").code == 0)
        #expect(try await bullpen("log", "1").output.contains("Paused for echo"))

        let count = try pictures(in: "ball").count
        #expect(try await hasFrames(count + 1))
        // In the middle of the next frame, which the program still finishes.
        try await Task.sleep(for: .milliseconds(300))
        kill(service.processIdentifier, SIGKILL)
        try await Task.sleep(for: .milliseconds(1500))
        let next = Process()
        try start(next)
        defer { next.terminate() }
        #expect(try await hasFrames(count + 4))
        #expect(try await bullpen("cancel", "1").code == 0)
        _ = try await bullpen("wait", "1", "--timeout", "20s")
        let log = try await bullpen("log", "1").output
        for frame in 1...(count + 3) {
            #expect(
                log.components(separatedBy: "Frame \(frame) finished").count == 2, "frame \(frame)\n\(log)")
        }
    }

    @Test("An agent learns the guide only after somebody agreed, and forgets it without a trace")
    func agents() async throws {
        struct Answer: Decodable { var agents: [Entry] }
        struct Entry: Decodable { var agent, state, file: String }
        let user = folder.appending(path: "user")
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        let mine = ["BULLPEN_USER_FOLDER": user.path]
        func states() async throws -> [String] {
            try await bullpen("agents", "--json", variables: mine).json(Answer.self).agents.map(\.state)
        }
        func names() throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: user.path) }
        #expect(try await states() == ["off", "off"])
        let unasked = try await bullpen("agents", "on", "codex", variables: mine)
        #expect(unasked.code == 2 && unasked.aside.contains("--yes"), "\(unasked.aside)")
        #expect(try names().isEmpty)
        #expect(try await bullpen("agents", "on", "codex", "--yes", variables: mine).code == 0)
        #expect(try await states() == ["off", "on"])
        let file = user.appending(path: ".agents/skills/bullpen/SKILL.md")
        #expect(
            try await String(contentsOf: file, encoding: .utf8) == bullpen("guide", "--skill").output)
        try "mine".write(to: file, atomically: true, encoding: .utf8)
        #expect(try await bullpen("agents", "off", "codex", variables: mine).code == 1, "it has changes")
        #expect(try await bullpen("agents", "off", "codex", "--even-edited", variables: mine).code == 0)
        #expect(try names().isEmpty)
    }

    @Test("A new version updates the guide that an older one wrote, as soon as it is sure to stay")
    func guideUpdate() async throws {
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let user = folder.appending(path: "user")
        let file = user.appending(path: ".agents/skills/bullpen/SKILL.md")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("older".utf8).write(to: file)
        try Data(#"{"codex":{"digests":["\#(digest(Data("older".utf8)))"],"folders":[]}}"#.utf8)
            .write(to: URL(filePath: home).appending(path: "agents.json"))
        func text() throws -> String { try String(contentsOf: file, encoding: .utf8) }

        service.terminate()
        service.waitUntilExit()
        // What an install leaves while it tries a version: a copy of the queue, and the mark of that version.
        let trial = BullpenHome(environment: environment()).versions.appending(path: "queue")
        try FileManager.default.createDirectory(at: trial, withIntermediateDirectories: true)
        try digest(Data(contentsOf: products.appending(path: "bullpend")))
            .write(to: trial.appending(path: "version"), atomically: true, encoding: .utf8)
        let log = folder.appending(path: "service.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let next = Process()
        try start(
            next, variables: ["BULLPEN_USER_FOLDER": user.path], log: FileHandle(forWritingTo: log))
        defer { next.terminate() }
        try await until("it answers") { try await bullpen("status").code == 0 }
        try await Task.sleep(for: .seconds(2))
        #expect(try text() == "older", "this version may still go")

        try FileManager.default.removeItem(at: trial)
        try await until("the guide is new") { try text() != "older" }
        #expect(try await text() == bullpen("guide", "--skill").output)
        try await until("the log says so") {
            try String(contentsOf: log, encoding: .utf8).contains("Updated the guide for Codex")
        }
    }

    @Test("Uninstalling asks about jobs first, then leaves only the rendered frames")
    func uninstall() async throws {
        // What it added for agents goes too, and one with changes stays.
        let user = folder.appending(path: "user")
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        let mine = ["BULLPEN_USER_FOLDER": user.path]
        for agent in ["codex", "claude-code"] {
            #expect(try await bullpen("agents", "on", agent, "--yes", variables: mine).code == 0)
        }
        try "mine".write(
            to: user.appending(path: ".claude/skills/bullpen/SKILL.md"), atomically: true, encoding: .utf8)
        let add = ["add", "--cpu", "--memory", "1MB", "--frames", "1-2", "--to", "out"]
        let script = ["--", "./render.sh", "{frame}", "{into}"]
        #expect(try await bullpen(all: add + script).code == 0)
        #expect(try await bullpen("wait", "1", "--timeout", "30s").code == 0)
        #expect(try await bullpen(all: add + ["--priority", "hold"] + script).code == 0)

        // This service wasn't installed, so nobody but the test can end it.
        let running = try await bullpen("uninstall", "--cancel-jobs")
        #expect(running.code == 3 && running.aside.contains("wasn't installed"), "\(running.aside)")
        #expect(try await bullpen("show", "2").code == 0, "nothing has changed")
        service.terminate()
        // `waitUntilExit` can wait forever once the test has moved on to another thread.
        while service.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        let refused = try await bullpen("uninstall")
        #expect(refused.code == 1 && refused.aside.contains("1 job hasn't ended"), "\(refused.aside)")
        let other = try await bullpen("uninstall", "--cancel-jobs", "--as", "Somebody else")
        #expect(other.code == 4 && other.aside.contains("belongs to Script"), "\(other.aside)")
        let done = try await bullpen("uninstall", "--cancel-jobs", variables: mine)
        #expect(
            done.output.contains("You added or changed the guide for agents yourself, so it was kept:"),
            "\(done.output)")
        #expect(
            try FileManager.default.subpathsOfDirectory(atPath: user.path).sorted() == [
                ".claude", ".claude/skills", ".claude/skills/bullpen", ".claude/skills/bullpen/SKILL.md",
            ])
        #expect(done.code == 0 && done.output.hasPrefix("Bullpen is uninstalled."), "\(done.aside)")
        #expect(!FileManager.default.fileExists(atPath: home))
        let out = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "out").path)
        #expect(out.sorted() == ["1.png", "2.png"])
        #expect(FileManager.default.isExecutableFile(atPath: products.appending(path: "bullpend").path))
        #expect(try await bullpen("uninstall").output == "Bullpen isn't installed.\n")
    }

    @Test("Mistakes come with help that works as it is typed")
    func help() async throws {
        for (command, name) in [
            (["add"], "add"), (["turn"], "turn"), (["add", "--estimate", "soon", "--", "a"], "add"),
            (["wait", "1", "--timeout", "x"], "wait"),
        ] {
            let result = try await bullpen(all: command)
            #expect(result.code == 2 && result.aside.hasSuffix("bullpen \(name) --help\n"), "\(result.aside)")
            #expect(try await bullpen(name, "--help").code == 0)
        }
        let lost = try await bullpen("feedback", "--tried", "a", "--missing", "b")
        #expect(lost.code == 2, "nothing may get lost without a word")
    }

    @Test("A checkpoint outside of a turn does nothing, so the same script runs anywhere")
    func checkpointAlone() async throws {
        #expect(try await bullpen("checkpoint").code == 0)
        #expect(try await bullpen("checkpoint", "--job", "999").code == 0)
        let nowhere = ["BULLPEN_JOB": "5", "BULLPEN_HOME": "/tmp/bullpen-none"]
        #expect(try await bullpen("checkpoint", variables: nowhere).code == 0)
    }

    @Test("Closing the window that follows a job doesn't stop it, and neither does a killed service")
    func outlives() async throws {
        let window = Process()
        window.executableURL = products.appending(path: "bullpen")
        window.arguments = [
            "run", "--cpu", "--memory", "1MB", "--frames", "1-8", "--to", "out", "--", "./render.sh",
            "{frame}", "{into}",
            "0.4",
        ]
        window.environment = environment()
        window.currentDirectoryURL = folder
        window.standardOutput = FileHandle.nullDevice
        try window.run()
        func done() async throws -> Int {
            try await bullpen("status", "1", "--json").json(JobReport.self).framesDone ?? 0
        }
        for _ in 0..<100 {
            if (try? await done()) ?? 0 >= 2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        kill(window.processIdentifier, SIGKILL)
        kill(service.processIdentifier, SIGKILL)
        try await Task.sleep(for: .milliseconds(200))
        let next = Process()
        try start(next)
        defer { next.terminate() }
        try await Task.sleep(for: .milliseconds(500))
        let end = try await bullpen("wait", "1", "--timeout", "60s")
        #expect(end.code == 0, "\(end.output) \(end.aside)")
        let log = try await bullpen("log", "1").output
        for frame in 1...8 {
            // The one that rendered while nobody was there can come twice, because a command can't say that it is whole.
            #expect(
                log.components(separatedBy: "Frame \(frame) finished").count == 2, "frame \(frame)\n\(log)")
        }
    }
}
