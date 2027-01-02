import BullpenCore
import Foundation
import Testing

@testable import BullpenProtocol

private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

/// These exact lines are what clients in other languages depend on. If one of these tests fails, an older client
/// may break: add fields freely, but never rename or remove one within version 1.
@Suite("Messages on the wire")
struct WireTests {
    @Test("The largest copy of an image fits into a question, however its path is written")
    func largestImage() throws {
        let ask = ImageAsk(
            job: JobID(12), file: "/" + String(repeating: "\u{1}", count: 4095), width: 1, height: 1,
            bytes: 1, modifiedAt: Date(), at: Date(),
            copyData: Data(repeating: 0xFF, count: ImageAsk.mostBytes),
            sender: Sender(name: "Script", project: "/" + String(repeating: "\u{1}", count: 4095)))
        let line = try Wire.line(asking: ask, id: 1)
        #expect(line.count < Wire.longestLine)
        #expect(try Wire.ask(ImageAsk.self, from: line).copyData == ask.copyData)
    }

    @Test("The copy of an image travels as its contents, and comes back as a path")
    func image() throws {
        let added = Date(timeIntervalSince1970: 1_800_000_000)
        let ask = ImageAsk(
            job: JobID(12), file: "/a.png", width: 4, height: 2, bytes: 9, modifiedAt: added, at: added,
            copyData: Data("x".utf8), sender: Sender(name: "Script"))
        let time = #""2027-01-15T08:00:00Z""#
        #expect(
            text(try Wire.line(asking: ask, id: 1))
                == #"{"ask":"image","id":1,"v":"1.2","with":{"at":\#(time),"bytes":9,"copy_data":"eA==","#
                + #""file":"/a.png","height":2,"job":12,"modified_at":\#(time),"sender":{"name":"Script"},"width":4}}"#
        )
        let image = JobImage(
            file: "/a.png", copyFile: "/b.png", width: 4, height: 2, at: added, bytes: 9, modifiedAt: added)
        #expect(
            text(try Wire.line(answering: 1, with: image))
                == #"{"answer":{"at":\#(time),"bytes":9,"copy_file":"/b.png","file":"/a.png","height":2,"#
                + #""modified_at":\#(time),"width":4},"id":1,"v":"1.2"}"#)
    }

    private let added = Date(timeIntervalSince1970: 1_800_000_000)

    private func job(_ state: JobReport.State, ended: Bool = false) -> JobReport {
        JobReport(
            job: JobID(1), name: "a", state: state, submittedBy: "b", addedAt: added,
            endedAt: ended ? added : nil,
            command: ["c"])
    }

    @Test("A question and its answer")
    func show() throws {
        let line = try Wire.line(asking: ShowAsk(job: JobID(12)), id: 7)
        #expect(text(line) == #"{"ask":"show","id":7,"v":"1.2","with":{"job":12}}"#)
        #expect(try Wire.envelope(of: line).ask == ShowAsk.name)
        #expect(try Wire.ask(ShowAsk.self, from: line).job == JobID(12))
    }

    @Test("A job report uses these words, and leaves out what isn't known")
    func report() throws {
        var job = JobReport(
            job: JobID(12), name: "Opening shot", state: .rendering, framesDone: 96, framesTotal: 240,
            timeLeft: TimeLeft(leastSeconds: 9900, mostSeconds: 10800, basedOn: .recentFrames),
            submittedBy: "Claude Code",
            addedAt: Date(timeIntervalSince1970: 1_800_000_000),
            command: ["blender", "-b", "opening.blend", "-a"],
            folder: "/tmp/opening")
        let expected =
            #"{"added_at":"2027-01-15T08:00:00Z","command":["blender","-b","opening.blend","-a"],"#
            + #""folder":"/tmp/opening","frames_done":96,"frames_total":240,"job":12,"name":"Opening shot","#
            + #""state":"rendering","submitted_by":"Claude Code","#
            + #""time_left":{"based_on":"recent_frames","least_seconds":9900,"most_seconds":10800}}"#
        #expect(text(try Wire.encode(job)) == expected)
        #expect(try Wire.decoder.decode(JobReport.self, from: Data(expected.utf8)) == job)

        job.reason = "r"
        job.log = "/l"
        job.note = "n"
        job.startedAt = added
        job.endedAt = added.addingTimeInterval(60)
        let whole = text(try Wire.encode(job))
        for field in [
            #""reason":"r""#, #""log":"/l""#, #""note":"n""#, #""started_at":"2027-01-15T08:00:00Z""#,
            #""ended_at":"2027-01-15T08:01:00Z""#,
        ] {
            #expect(whole.contains(field))
        }
    }

    @Test("Status")
    func status() throws {
        let line = try Wire.line(asking: StatusAsk(), id: 1)
        #expect(text(line) == #"{"ask":"status","id":1,"v":"1.2","with":{}}"#)
        func one(_ state: String, ended: String = "") -> String {
            #"{"added_at":"2027-01-15T08:00:00Z","command":["c"],\#(ended)"job":1,"name":"a","#
                + #""state":"\#(state)","submitted_by":"b"}"#
        }
        let failed = one("failed", ended: #""ended_at":"2027-01-15T08:00:00Z","#)
        let answer = StatusAsk.Answer(
            rendering: [job(.rendering)], line: [job(.held)], ended: [job(.failed, ended: true)])
        #expect(
            text(try Wire.line(answering: 1, with: answer))
                == #"{"answer":{"ended":[\#(failed)],"line":[\#(one("held"))],"#
                + #""rendering":[\#(one("rendering"))]},"id":1,"v":"1.2"}"#)
    }

    @Test("Add, with every field")
    func add() throws {
        var add = AddAsk(
            command: ["./render.sh"], directory: "/tmp", environment: ["PATH": "/bin"],
            sender: Sender(name: "Codex", project: "/p", session: "s"))
        add.name = "n"
        add.folder = "/out"
        add.frames = try FrameSet(parsing: "1-240")
        add.frameCommand = ["one", "{frame}"]
        add.testFrames = try FrameSet(parsing: "1,120")
        add.firstFrames = try FrameSet(parsing: "5")
        add.workload = .gpu
        add.memoryBytes = 1024
        add.expectedSeconds = 60
        add.waitsFor = [JobID(3)]
        add.allowPauses = false
        add.note = "hi"
        let expected =
            #"{"ask":"add","id":2,"v":"1.2","with":{"allow_pauses":false,"command":["./render.sh"],"#
            + #""directory":"/tmp","environment":{"PATH":"/bin"},"expected_seconds":60,"first_frames":"5","#
            + #""folder":"/out","frame_command":["one","{frame}"],"frames":"1-240","memory_bytes":1024,"#
            + #""name":"n","note":"hi","sender":{"name":"Codex","project":"/p","session":"s"},"#
            + #""test_frames":"1,120","waits_for":[3],"workload":"gpu"}}"#
        #expect(text(try Wire.line(asking: add, id: 2)) == expected)
        let read = try Wire.ask(AddAsk.self, from: Data(expected.utf8))
        #expect(text(try Wire.line(asking: read, id: 2)) == expected)
    }

    @Test("The files of a job, and what became of them")
    func inputs() throws {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        var turn = TurnAsk(command: ["./look.py"], directory: "/p", sender: Sender(name: "Codex"))
        turn.inputs = [InputFile(file: "/p/look.py", bytes: 7, modifiedAt: day, inode: 9)]
        #expect(
            text(try Wire.line(asking: turn, id: 3))
                == #"{"ask":"turn","id":3,"v":"1.2","with":{"command":["./look.py"],"directory":"/p","#
                + #""inputs":[{"bytes":7,"file":"/p/look.py","inode":9,"modified_at":"2027-01-15T08:00:00Z"}],"#
                + #""sender":{"name":"Codex"}}}"#)
        let changes = [FileChange(file: "/a", savedAt: day), FileChange(file: "/b", savedAt: nil)]
        #expect(
            text(
                try Wire.line(
                    asking: TurnEndAsk(job: JobID(4), exitCode: 0, filesChanged: changes), id: 3))
                == #"{"ask":"turn_end","id":3,"v":"1.2","with":{"exit_code":0,"files_changed":["#
                + #"{"file":"/a","saved_at":"2027-01-15T08:00:00Z"},{"file":"/b"}],"job":4}}"#)
    }

    @Test("Plug-ins, with every field")
    func plugins() throws {
        let ask = PluginsAsk(
            add: "/a", replaces: true, onlyLooks: true, remove: "b",
            sender: Sender(name: "You", isPerson: true))
        #expect(
            text(try Wire.line(asking: ask, id: 3))
                == #"{"ask":"plugins","id":3,"v":"1.2","with":{"add":"/a","only_looks":true,"remove":"b","#
                + #""replaces":true,"sender":{"is_person":true,"name":"You"}}}"#)
        let one = PluginReport(name: "Sample", version: "1.0", programs: ["sampler"], gpu: true, folder: "/p")
        let shown = #"{"folder":"/p","gpu":true,"name":"Sample","programs":["sampler"],"version":"1.0"}"#
        #expect(
            text(try Wire.line(answering: 3, with: PluginsAsk.Answer(plugins: [one], plugin: one)))
                == #"{"answer":{"plugin":\#(shown),"plugins":[\#(shown)]},"id":3,"v":"1.2"}"#)
        #expect(one.takes(["/opt/bin/Sampler", "x"]) && !one.takes(["sampler2"]) && !one.takes([]))
    }

    @Test("Control, with every action")
    func control() throws {
        let words = ControlAsk.Action.allCases.map(\.rawValue)
        #expect(words == ["pause", "resume", "cancel", "approve", "stop_after_frame", "resume_replacing"])
        let ask = ControlAsk(job: JobID(4), action: .stopAfterFrame, sender: Sender(name: "Codex"))
        #expect(
            text(try Wire.line(asking: ask, id: 3))
                == #"{"ask":"control","id":3,"v":"1.2","with":{"action":"stop_after_frame","job":4,"#
                + #""sender":{"name":"Codex"}}}"#)
    }

    @Test("A refusal, with and without the question's number")
    func refusal() throws {
        let problem = Problem(.noSuchJob, "There is no job 12")
        let rest = #","problem":{"code":"no_such_job","message":"There is no job 12"},"v":"1.2"}"#
        #expect(text(try Wire.line(refusing: 7, because: problem)) == #"{"id":7"# + rest)
        let unread = try Wire.line(refusing: nil, because: problem)
        #expect(text(unread) == #"{"id":null"# + rest)
        #expect(Wire.id(of: unread) == nil)
        #expect(Wire.id(of: try Wire.line(refusing: 7, because: problem)) == 7)
        #expect(throws: problem) { try Wire.answer(to: ShowAsk.self, from: unread) }
    }

    @Test("The fixed words")
    func words() {
        let states: [JobReport.State] = [
            .held, .waiting, .rendering, .pausedForJob, .paused, .needsApproval, .finished, .failed,
            .cancelled,
        ]
        #expect(
            states.map(\.rawValue) == [
                "held", "waiting", "rendering", "paused_for_job", "paused", "needs_approval", "finished",
                "failed",
                "cancelled",
            ])
        let bases: [TimeLeft.Basis] = [.recentFrames, .pastRender, .submitter]
        #expect(bases.map(\.rawValue) == ["recent_frames", "past_render", "submitter"])
        let codes: [Problem.Code] = [
            .badRequest, .unknownAsk, .versionMismatch, .noSuchJob, .notPossibleNow, .needsApproval,
            .internalError,
        ]
        #expect(
            codes.map(\.rawValue) == [
                "bad_request", "unknown_ask", "version_mismatch", "no_such_job", "not_possible_now",
                "needs_approval", "internal_error",
            ])
    }

    @Test("Variable names keep their spelling")
    func environment() throws {
        var add = AddAsk(
            command: ["./render.sh"], directory: "/tmp",
            environment: ["PATH": "/usr/bin", "MY_SCENE_NAME": "a", "camelCase": "b"],
            sender: Sender(name: "Script"))
        add.frames = try FrameSet(parsing: "1-240")
        let line = try Wire.line(asking: add, id: 1)
        let read = try Wire.ask(AddAsk.self, from: line)
        #expect(read.environment == add.environment)
        #expect(read.frames == add.frames)
    }

    @Test("Newer fields don't confuse an older client")
    func unknownFields() throws {
        let line = Data(#"{"v":"1.9","id":3,"ask":"show","with":{"job":4,"later":true},"extra":[]}"#.utf8)
        #expect(try Wire.envelope(of: line).id == 3)
        #expect(try Wire.ask(ShowAsk.self, from: line).job == JobID(4))
    }

    @Test("Newer words don't cost an older client the whole answer")
    func unknownWords() throws {
        let start = #"{"v":"1.4","id":1,"answer":{"rendering":[],"ended":[],"line":[{"job":1,"name":"a","#
        let line = Data(
            (start
                + #""state":"verifying","submitted_by":"b","added_at":"2027-01-15T08:00:00Z","command":[],"#
                + #""time_left":{"least_seconds":1,"most_seconds":2,"based_on":"stars"}}]}}"#).utf8)
        let answer = try Wire.answer(to: StatusAsk.self, from: line)
        #expect(answer.line.first?.state.rawValue == "verifying")
        #expect(answer.line.first?.timeLeft?.basedOn.rawValue == "stars")
    }

    @Test("A question with nothing to add needs no `with`")
    func withoutWith() throws {
        let line = Data(#"{"v":"1.0","id":1,"ask":"status"}"#.utf8)
        #expect(throws: Never.self) { try Wire.ask(StatusAsk.self, from: line) }
        #expect(throws: Problem(.badRequest, #""show" has a missing or wrong value: job"#)) {
            try Wire.ask(ShowAsk.self, from: line)
        }
    }

    @Test("Another major version is named as the problem, whatever else changed")
    func versions() throws {
        let newer = #expect(throws: Refusal.self) {
            try Wire.envelope(of: Data(#"{"v":"2.0","id":"abc","question":"status"}"#.utf8))
        }
        #expect(newer?.problem.code == .versionMismatch)
        #expect(newer?.id == nil)
        #expect(newer?.problem.message.contains("client speaks version 2.0") == true)

        let answer = #expect(throws: Problem.self) {
            try Wire.answer(to: ShowAsk.self, from: Data(#"{"v":"2.0","id":3,"answer":{}}"#.utf8))
        }
        #expect(answer?.code == .versionMismatch)
        #expect(answer?.message.contains("service speaks 2.0") == true)

        for wrong in ["1", "1.", ".1", "1..0", ".1.0", "+1.0", "1.-3", "1.0.0", "a.b", ""] {
            #expect(throws: (any Error).self, "\(wrong)") {
                try Wire.decoder.decode([ProtocolVersion].self, from: Data("[\"\(wrong)\"]".utf8))
            }
        }
    }

    @Test("Refusals say what is wrong")
    func refusals() throws {
        #expect(throws: Refusal(Problem(.badRequest, "The message isn't valid Bullpen JSON"))) {
            try Wire.envelope(of: Data("hello".utf8))
        }
        #expect(throws: Refusal(Problem(.badRequest, "The message has a missing or wrong value: id"))) {
            try Wire.envelope(of: Data(#"{"v":"1.0","id":"a1","ask":"show"}"#.utf8))
        }
        #expect(throws: Refusal(id: 3, Problem(.badRequest, "The message has a missing or wrong value: v"))) {
            try Wire.envelope(of: Data(#"{"id":3,"ask":"show"}"#.utf8))
        }
        let long = Data(repeating: 32, count: Wire.longestLine + 1)
        #expect(throws: Refusal(Problem(.badRequest, "The message is too long"))) {
            try Wire.envelope(of: long)
        }
        // Fields are named the way the sender wrote them.
        let add =
            #"{"v":"1.0","id":3,"ask":"add","with":{"command":[],"directory":"/","sender":{"name":"a"},"#
        #expect(throws: Problem(.badRequest, #""add" has a missing or wrong value: frame_command"#)) {
            try Wire.ask(AddAsk.self, from: Data((add + #""environment":{},"frame_command":1}}"#).utf8))
        }
        #expect(throws: Problem(.badRequest, #""add" has a missing or wrong value: waits_for.1"#)) {
            try Wire.ask(AddAsk.self, from: Data((add + #""environment":{},"waits_for":[1,"b"]}}"#).utf8))
        }
        #expect(throws: Problem(.badRequest, #""add" has a missing or wrong value: environment.myVar"#)) {
            try Wire.ask(AddAsk.self, from: Data((add + #""environment":{"myVar":1}}}"#).utf8))
        }
        #expect(throws: Problem(.badRequest, #""show" has a missing or wrong value: job"#)) {
            try Wire.ask(ShowAsk.self, from: Data(#"{"v":"1.0","id":3,"ask":"show","with":{}}"#.utf8))
        }
        let newer = #expect(throws: Refusal.self) {
            try Wire.envelope(of: Data(#"{"v":"2.0","id":3,"ask":"show"}"#.utf8))
        }
        #expect(newer?.id == 3)
        let refusal = try Wire.line(refusing: 7, because: Problem(.noSuchJob, "There is no job 12"))
        #expect(throws: Problem(.noSuchJob, "There is no job 12")) {
            try Wire.answer(to: ShowAsk.self, from: refusal)
        }
    }

    @Test("Exit codes stay the same")
    func exitCodes() {
        #expect(ExitCode.allCases.map(\.rawValue) == [0, 1, 2, 3, 4, 5, 6, 7, 125])
        #expect(ExitCode(for: job(.finished)) == .done)
        #expect(ExitCode(for: job(.failed)) == .failed)
        #expect(ExitCode(for: job(.cancelled)) == .cancelled)
        #expect(ExitCode(for: job(.needsApproval)) == .needsApproval)
        for state in [JobReport.State.held, .waiting, .rendering, .pausedForJob, .paused] {
            #expect(ExitCode(for: job(state)) == nil)
            // Back in line after a retry, with an old end time.
            #expect(ExitCode(for: job(state, ended: true)) == nil)
        }
        // A state from a newer service: keep waiting, and never call it a success.
        #expect(ExitCode(for: job(.init(rawValue: "verifying"))) == nil)
        #expect(ExitCode(for: job(.init(rawValue: "abandoned"), ended: true)) == .failed)
    }

    @Test("A new session of the same agent in the same project owns its jobs")
    func ownership() {
        let before = Sender(name: "Claude Code", project: "/projects/one", session: "a")
        #expect(before.owns(Sender(name: "Claude Code", project: "/projects/one", session: "b")))
        #expect(!before.owns(Sender(name: "Codex", project: "/projects/one")))
        #expect(!before.owns(Sender(name: "Claude Code", project: "/projects/two")))
        // Two scripts that say nothing about themselves are not the same sender.
        #expect(!Sender(name: "Script").owns(Sender(name: "Script")))
        #expect(Sender(name: "Script", session: "a").owns(Sender(name: "Script", session: "a")))
    }
}
