import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@Suite("Options of a job")
struct JobOptionsTests {
    private func file(_ text: String) throws -> JobOptions { try JobOptions(file: Data(text.utf8)) }
    private func message(_ text: String) -> String? {
        do { _ = try file(text) } catch { return (error as? Problem)?.message }
        return nil
    }

    @Test("A job file has the names that the options of the command have, and survives a round trip")
    func roundTrip() throws {
        let options = try file(
            """
            {"command": "blender -b shot.blend -a", "name": "Shot", "to": "frames", "frames": "1-240",
             "test-frames": "1,120", "first-frames": "60", "every": 10, "rest-in-background": true,
             "priority": "background", "estimate": "2h", "memory": "18GB", "cpu": true, "no-pauses": true,
             "replace": true, "note": "Check the sky"}
            """)
        #expect(try JobOptions(file: options.file) == options)
        #expect(
            options.typed == [
                "--frames", "1-240", "--test-frames", "1,120", "--first-frames", "60", "--every", "10",
                "--rest-in-background", "--to", "frames", "--priority", "background", "--estimate", "2h",
                "--memory",
                "18GB", "--cpu", "--no-pauses", "--replace", "--note", "Check the sky",
            ])
        var ask = AddAsk(command: ["x"], directory: "/work", environment: [:], sender: Sender(name: "You"))
        try options.apply(to: &ask, in: "/work/shot")
        #expect(ask.folder == "/work/shot/frames" && ask.name == "Shot" && ask.frames?.count == 240)
        #expect(ask.everyNth == 10 && ask.restInBackground == true && ask.placement == .background)
        #expect(ask.expectedSeconds == 7200 && ask.memoryBytes == 18 << 30 && ask.workload == .cpu)
        #expect(ask.allowPauses == false && ask.replaces == true && ask.note == "Check the sky")
    }

    @Test("A mistake in a job file is named")
    func mistakes() {
        #expect(message("[1]")?.hasPrefix("It isn't a job file") == true)
        #expect(
            message(#"{"fraems": "1-9"}"#)?.hasPrefix("There is no option \"fraems\". A job file can have")
                == true)
        #expect(message(#"{"every": "ten"}"#) == "every takes a number")
        #expect(message(#"{"cpu": "yes"}"#) == "cpu takes true or false")
        #expect(message(#"{"frames": 9}"#) == "frames takes text in quotation marks")
    }

    @Test("What is said first counts first, and one kind of work leaves no room for the other")
    func over() throws {
        let typed = try file(#"{"frames": "5", "gpu": true}"#)
        let preset = try file(#"{"frames": "1-9", "cpu": true, "every": 3}"#)
        let both = typed.over(preset)
        #expect(both.frames == "5" && both.every == 3 && both.gpu == true && both.cpu == nil)
        #expect(typed.over(nil) == typed && JobOptions().over(preset) == preset)
    }

    @Test("A preset is checked when it is saved")
    func presets() throws {
        for text in [
            "{}", #"{"command": "x"}"#, #"{"name": "Shot"}"#, #"{"frames": "x"}"#,
            #"{"priority": "after:3"}"#,
            #"{"cpu": true, "gpu": true}"#,
        ] { #expect(throws: Problem.self, "\(text)") { try file(text).checkPreset() } }
        try file(#"{"to": "frames", "priority": "hold"}"#).checkPreset()
    }
}
