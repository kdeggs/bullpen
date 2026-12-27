import BullpenCore
import Foundation
import Testing

@testable import BullpenProtocol

private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

/// These exact lines are what clients in other languages depend on. If one of these tests fails, an older client
/// may break: add fields freely, but never rename or remove one within version 1.
@Suite("Messages on the wire")
struct WireTests {
    @Test("A question and its answer")
    func show() throws {
        let line = try Wire.line(asking: ShowAsk(job: JobID(12)), id: 7)
        #expect(text(line) == #"{"ask":"show","id":7,"v":"1.0","with":{"job":12}}"#)
        #expect(try Wire.envelope(of: line).ask == ShowAsk.name)
        #expect(try Wire.ask(ShowAsk.self, from: line).job == JobID(12))
    }

    @Test("A job report uses these words, and leaves out what isn't known")
    func report() throws {
        var job = JobReport(
            job: JobID(12), name: "Opening shot", state: .rendering, framesDone: 96, framesTotal: 240,
            timeLeft: TimeLeft(leastSeconds: 9900, mostSeconds: 10800, basedOn: .recentFrames),
            sentBy: "Claude Code",
            addedAt: Date(timeIntervalSince1970: 1_800_000_000),
            command: ["blender", "-b", "opening.blend", "-a"],
            folder: "/tmp/opening")
        let expected =
            #"{"added_at":"2027-01-15T08:00:00Z","command":["blender","-b","opening.blend","-a"],"#
            + #""folder":"/tmp/opening","frames_done":96,"frames_total":240,"job":12,"name":"Opening shot","#
            + #""sent_by":"Claude Code","state":"rendering","#
            + #""time_left":{"based_on":"recent_frames","least_seconds":9900,"most_seconds":10800}}"#
        #expect(text(try Wire.encode(job)) == expected)
        #expect(try Wire.decoder.decode(JobReport.self, from: Data(expected.utf8)) == job)

        job.state = .needsApproval
        #expect(text(try Wire.encode(job)).contains(#""state":"needs_approval""#))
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

    @Test("Refusals say what is wrong")
    func refusals() throws {
        #expect(throws: Problem(.badRequest, "The message isn't valid Bullpen JSON")) {
            try Wire.envelope(of: Data("hello".utf8))
        }
        #expect(throws: Problem(.badRequest, #""show" has a missing or wrong value: job"#)) {
            try Wire.ask(ShowAsk.self, from: Data(#"{"v":"1.0","id":3,"ask":"show","with":{}}"#.utf8))
        }
        let newer = #expect(throws: Problem.self) {
            try Wire.envelope(of: Data(#"{"v":"2.0","id":3,"ask":"show"}"#.utf8))
        }
        #expect(newer?.code == .versionMismatch)
        let refusal = try Wire.line(refusing: 7, because: Problem(.noSuchJob, "There is no job 12"))
        #expect(throws: Problem(.noSuchJob, "There is no job 12")) {
            try Wire.answer(to: ShowAsk.self, from: refusal)
        }
    }

    @Test("Exit codes stay the same")
    func exitCodes() {
        #expect(ExitCode.allCases.map(\.rawValue) == [0, 1, 2, 3, 4, 5, 6, 125])
        #expect(
            JobReport.State.allCases.filter { ExitCode(for: $0) == nil } == [
                .held, .waiting, .rendering, .onBreak, .paused,
            ])
    }

    @Test("A new session of the same agent in the same project owns its jobs")
    func ownership() {
        let before = Sender(name: "Claude Code", project: "/films/one", session: "a")
        #expect(before.owns(Sender(name: "Claude Code", project: "/films/one", session: "b")))
        #expect(!before.owns(Sender(name: "Codex", project: "/films/one")))
        #expect(!before.owns(Sender(name: "Claude Code", project: "/films/two")))
    }
}
