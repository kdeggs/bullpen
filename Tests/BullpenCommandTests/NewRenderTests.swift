import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenCommand
@testable import BullpenScreens

@Suite("The app and the command add the same job")
struct NewRenderTests {
    private let person = Sender(name: "You", isPerson: true)
    private let path = "/usr/bin:/bin"

    /// Reads a line the way a shell does, and returns the folder and the words after `bullpen add`.
    private func inShell(_ line: String) throws -> (folder: String, words: [String]) {
        let (process, output) = (Process(), Pipe())
        process.executableURL = URL(filePath: "/bin/zsh")
        process.arguments = ["-f", "-c", "bullpen() { printf '%s\\0' \"$PWD\" \"$@\"; }\n" + line]
        process.standardOutput = output
        try process.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        let words = text.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
        #expect(process.terminationStatus == 0 && words.dropFirst().first == "add", "\(line)")
        return (words.first ?? "", Array(words.dropFirst(2)))
    }

    private static let drafts: [NewRender] = {
        var blender = NewRender()
        blender.scene = "~/Movies/shot 7/it's \"here\".blend"
        var full = blender
        (full.frames, full.testFrames, full.firstFrames) = ("1-240", "1, 120, 240", "1-240x60")
        full.copyTo = "~/Backup of shots/7"
        (full.folder, full.waitsFor, full.allowsPauses) = ("~/Movies/shot07/frames/", JobID(12), false)
        var early = blender
        (early.everyNth, early.restInBackground) = (10, true)
        var idle = blender
        // Nothing comes first, so there is no rest.
        idle.restInBackground = true
        var drafts = [blender, full, early, idle]
        for (priority, place) in [
            (NewRender.Priority.first, Placement.byHand(.next)), (.background, .byHand(.next)),
            (.manual, .byHand(.next)), (.manual, .byHand(.after(JobID(3)))), (.manual, .byHand(.hold)),
        ] {
            var draft = blender
            (draft.priority, draft.place) = (priority, place)
            drafts.append(draft)
        }
        var video = NewRender()
        (video.source, video.firstPicture) = (.ffmpeg, "/tmp/100% done/shot_0012.png")
        (video.audio, video.video, video.frameRate) = ("/tmp/sound $1.wav", "/tmp/shot.mov", "23.976")
        // Left over from another source, and no part of this job.
        (video.frames, video.folder, video.allowsPauses) = ("1-9", "/tmp/x", false)
        drafts.append(video)
        var own = NewRender()
        (own.source, own.directory) = (.command, "/usr/share")
        own.command = #"./render.sh --name "a 'b' c" --out \$x '' "#
        drafts.append(own)
        own.command = "./render.sh 'a}' '{{a},b}' '~name' {}"
        drafts.append(own)
        own.command = "./render.sh 'out.{png,exr}' '{1..3}' '=ls' \\\n  --name \"two \\\nlines\""
        drafts.append(own)
        own.command = "./render.sh --frame {frame} --out {into}"
        (own.frames, own.folder) = ("1,5,9", "/tmp/out here")
        // The scene knows its frames and its folder, as with Blender.
        var plugin = NewRender()
        plugin.plugins = [
            .init(name: "Sample", version: "1", programs: ["sampler"], gpu: true, folder: "/")
        ]
        (plugin.source, plugin.directory, plugin.command) = (.command, "/usr/share", "sampler shot.json")
        drafts.append(plugin)
        (plugin.frames, plugin.testFrames, plugin.folder) = ("1-9", "5", "/tmp/out")
        (plugin.everyNth, plugin.allowsPauses) = (3, false)
        drafts.append(plugin)
        return drafts + [own]
    }()

    @Test("Each job is the one that its command adds", arguments: drafts)
    func same(_ draft: NewRender) throws {
        let ask = try draft.ask(person, path: path)
        let (folder, words) = try inShell(try draft.typed())
        var typed = try NewJob.parse(words).ask(preset: nil, environment: ["PATH": path], directory: folder)
        typed.sender = person
        // Every path is whole, so only a command of your own depends on the folder.
        if draft.source == .command {
            #expect(folder == "/usr/share")
        } else {
            typed.directory = ask.directory
        }
        #expect(try Wire.encode(typed) == Wire.encode(ask))
    }

    @Test("A job file adds the same job from the command and from the form, wherever the folder is")
    func jobFile() throws {
        let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let home = folder.path(percentEncoded: false)
        let place = home.hasSuffix("/") ? String(home.dropLast()) : home
        func check(_ text: String, _ look: (AddAsk) -> Bool) throws {
            let file = folder.appending(path: "render.json")
            try text.write(to: file, atomically: true, encoding: .utf8)
            var typed = try NewJob.parse(["--file", place + "/render.json"]).ask(
                preset: nil, environment: ["PATH": path], directory: "/usr")
            typed.sender = person
            // The command runs in the folder of the file, so there it can name the scene alone.
            func whole(_ words: [String]) -> [String] {
                words.map { $0.hasSuffix(".blend") && !$0.hasPrefix("/") ? place + "/" + $0 : $0 }
            }
            typed.command = whole(typed.command)
            var form = NewRender()
            try form.open(JobOptions(file: Data(text.utf8)), in: place)
            var ask = try form.ask(person, path: path)
            ask.command = whole(ask.command)
            #expect(try Wire.encode(typed) == Wire.encode(ask))
            #expect(look(ask), "\(ask)")
            // Saved again, it is still the same job.
            var again = NewRender()
            try again.open(try JobOptions(file: form.jobFile(in: place).file), in: place)
            #expect(
                try Wire.encode(again.ask(person, path: path)) == Wire.encode(form.ask(person, path: path)))
            #expect(try !String(decoding: form.jobFile(in: place).file, as: UTF8.self).contains(place))
        }
        try check(
            #"{"command": "blender -b 'shot 7.blend' -a", "to": "frames", "copy-to": "copies", "frames": "1-9", "memory": "18GB", "name": "Shot"}"#
        ) {
            $0.command.contains(place + "/shot 7.blend") && $0.folder == place + "/frames"
                && $0.memoryBytes == 18 << 30
        }
        // Blender with options of its own keeps everything, too.
        try check(
            #"{"command": "blender -b shot.blend -E CYCLES -a", "to": "out", "copy-to": "second", "frames": "1-9", "test-frames": "1", "no-pauses": true}"#
        ) {
            $0.command.contains("CYCLES") && $0.folder == place + "/out" && $0.copyTo == place + "/second"
                && $0.testFrames?.count == 1 && $0.allowPauses == false && $0.frameCommand == nil
        }
        try check(#"{"command": "./all.sh", "then": "./done.sh 'all of {name}' {state}"}"#) {
            $0.afterwards == ["./done.sh", "all of {name}", "{state}"]
        }
        for wrong in [
            #"{"then": "./done.sh 'open"}"#, #"{"priority": "backgruond"}"#, #"{"every": 1}"#,
            #"{"rest-in-background": true}"#,
        ] {
            var form = NewRender()
            #expect(throws: NewRender.Incomplete.self) {
                try form.open(JobOptions(file: Data(wrong.utf8)), in: place)
            }
        }
        var waits = NewRender()
        (waits.scene, waits.waitsFor) = (place + "/a.blend", JobID(3))
        #expect(throws: NewRender.Incomplete.self) { _ = try waits.jobFile(in: place) }
        (waits.waitsFor, waits.priority, waits.place) = (nil, .manual, .byHand(.after(JobID(12))))
        #expect(throws: NewRender.Incomplete.self) { _ = try waits.jobFile(in: place) }
        try check(#"{"command": "./all.sh", "to": "out", "no-pauses": true, "memory": "18GB"}"#) {
            $0.folder == place + "/out" && $0.allowPauses == false && $0.memoryBytes == 18 << 30
        }
        try check(#"{"command": "./r.sh {frame} {into}", "to": "out", "frames": "1,3", "priority": "hold"}"#)
        {
            $0.directory == place && $0.frameCommand?.count == 3 && $0.placement == .byHand(.hold)
        }
    }

    @Test("What is typed counts before the job file, and that before the preset")
    func order() throws {
        let file = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try #"{"frames": "1-9", "every": 3, "to": "beside"}"#.write(
            to: file, atomically: true, encoding: .utf8)
        var preset = JobOptions()
        (preset.frames, preset.every, preset.priority, preset.to) = ("1-99", 5, "background", "here")
        let words = ["--file", file.path, "--frames", "7", "--", "blender", "-b", "/a.blend", "-a"]
        let ask = try NewJob.parse(words).ask(preset: preset, environment: [:], directory: "/work")
        #expect(ask.frames == FrameSet([7]) && ask.everyNth == 3 && ask.placement == .background)
        #expect(ask.folder == JobOptions.whole("beside", in: file.deletingLastPathComponent().path))
        #expect(ask.directory == "/work")
        let without = try NewJob.parse(["--", "blender", "-b", "/a.blend", "-a"])
            .ask(preset: preset, environment: [:], directory: "/work")
        #expect(without.folder == "/work/here" && without.frames?.count == 99)
        #expect(throws: (any Error).self) {
            _ = try NewJob.parse(["--file", "/none.json"]).ask(preset: nil, environment: [:], directory: "/")
        }
    }

    @Test("A preset fills in the form, keeps what the form has no field for, and leaves the scene alone")
    func preset() throws {
        var form = NewRender()
        (form.scene, form.folder, form.testFrames, form.everyNth) = ("/a.blend", "/out", "1", 10)
        var options = JobOptions()
        (options.frames, options.memory, options.priority, options.noPauses) = ("1-9", "18GB", "first", true)
        form.apply(options)
        #expect(
            form.scene == "/a.blend" && form.folder == "/out" && form.testFrames.isEmpty && form.everyNth == 1
        )
        #expect(form.priority == .first && !form.allowsPauses && form.further.typed == ["--memory", "18GB"])
        #expect(try form.preset() == options)
        #expect(try form.typed().contains("--memory 18GB"))
        // A command in one piece has no fields for frames. What the preset says is shown and sent all the same.
        (form.source, form.command, form.directory) = (.command, "./all.sh", "/shot")
        #expect(form.extras.typed.contains("--no-pauses") && form.extras.frames == "1-9")
        #expect(try form.typed().contains("--no-pauses") && form.typed().contains("--frames 1-9"))
        form.leaveOutExtras()
        #expect(form.extras.isEmpty)
        #expect(try form.typed() == "cd /shot && bullpen add --priority first -- ./all.sh")
        // With frames there are fields again, and nothing beside them.
        form.apply(options)
        form.command = "./one.sh {frame}"
        #expect(form.extras.typed == ["--memory", "18GB"] && form.frames == "1-9")
    }

    @Test("The command that the export screen shows says the same as the screen") @MainActor
    func exportCommand() async throws {
        let folder = URL.temporaryDirectory.appending(path: "bullpen test \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["f_1.png", "f_3.png", "other_1.png"] {
            try Data("x".utf8).write(to: folder.appending(path: name))
        }
        var job = JobReport(
            job: JobID(1), name: "Shot", state: .finished, submittedBy: "You", addedAt: Date(),
            command: ["x"],
            folder: folder.path)
        job.details = .init()
        let export = VideoExporting(job)
        export.sequence = "f_####.png"
        await export.lookAtFrames()
        (export.frames, export.fps, export.name) = ("1-3", "23.976", "my shot")
        (export.lines[1].isOn, export.replaces, export.repeatsMissing) = (true, true, true)
        let typed = try #require(export.typed())
        let words = try CommandLineText.words(typed.replacing(" \\\n", with: ""))
        #expect(words.prefix(2) == ["bullpen", "export"])
        let command = try ExportCommand.parse(Array(words.dropFirst(2)))
        #expect(command.folder == folder.path && command.frames == "1-3" && command.fps == 23.976)
        #expect(command.missing == .repeat && command.replace && command.name == "my shot")
        #expect(command.format == "h264:1080p,hevc" && command.sequence == "f_####.png")
        #expect(NewRender.whole(command.to ?? "") == folder.deletingLastPathComponent().path)
    }

    @Test("An image sequence is found from its first picture")
    func sequence() {
        func found(_ picture: String) -> [String]? {
            NewRender.sequence(picture).map { [$0.pattern, $0.number] }
        }
        #expect(found("/shot/0001.png") == ["/shot/%04d.png", "1"])
        #expect(found("/shot 2/v2_take3_00120.exr") == ["/shot 2/v2_take3_%05d.exr", "120"])
        #expect(found("/50%/7.png") == ["/50%%/%01d.png", "7"])
        #expect(found("/shot/title.png") == nil && found("/shot/title.jp2") == nil)
        #expect(found("/shot/a_0001.jp2") == ["/shot/a_%04d.jp2", "1"])
    }

    @Test("What is missing is said in words")
    func incomplete() {
        func problem(_ change: (inout NewRender) -> Void) -> String? {
            var draft = NewRender()
            change(&draft)
            do { _ = try draft.ask(person, path: path) } catch {
                #expect(throws: NewRender.Incomplete.self) { _ = try draft.typed() }
                return (error as? NewRender.Incomplete)?.sentence
            }
            return nil
        }
        #expect(problem { _ in } == "Choose a scene file")
        #expect(
            problem { ($0.scene, $0.frames) = ("/a.blend", "all") }
                == "Frames takes numbers such as 1-240, 1, 60, 120 or 1-100x10")
        #expect(problem { ($0.source, $0.command) = (.command, " ") } == "Type a command")
        #expect(
            problem { ($0.source, $0.command) = (.command, "render | tee log") }
                == "Only a shell understands \"|\". Put the command into a script")
        #expect(
            problem { ($0.source, $0.command, $0.directory) = (.command, "r {frame}", "/tmp") }
                == "Say which frames to render")
        #expect(problem { ($0.scene, $0.frames) = ("/a.blend", "1 60 120") } != nil)
        #expect(
            problem {
                ($0.source, $0.firstPicture, $0.video) = (.ffmpeg, "/tmp/0001.png", "/bin/sh")
            } == "There is a file with the name of the video already. Choose another name")
        #expect(problem { $0.source = .ffmpeg } == "Choose the first frame of an image sequence")
    }

    @Test(
        "A typed command has the words that a shell would see",
        arguments: [
            "a b  c", #"a 'b c' "d e""#, #"a\ b \'"#, #""a \"b\" \\ \n""#, "'' \"\"", "a'b'\"c\"d",
            "~ ~/x a~", "a\u{A0}b c", "{} {a}b",
            "--out={into} {frame}", "a=~/b", "é 'ü'", "a \\\n b\\\nc",
            "'{a,b}' {frame},1 a..b \\{a,b\\} \\=x",
        ])
    func words(_ line: String) throws {
        #expect(try CommandLineText.words(line) == inShell("bullpen add " + line).words)
    }

    @Test(
        "What only a shell can do is refused",
        arguments: [
            "a | b", "a > b", "a $HOME", "\"$x\"", "a `b`", "a}", "{{a},b}", "{a", "~name", "~name/x",
            "a ~\u{A0}b",
            "*.png", "a; b", "out.{png,exr}", "x{1..3}",
            "=ls", "a\nb", "'a", "a\\",
        ])
    func refused(_ line: String) {
        #expect(throws: CommandLineText.Problem.self) { _ = try CommandLineText.words(line) }
    }
}
