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
        #expect(
            process.terminationStatus == 0 && ["add", "again"].contains(words.dropFirst().first), "\(line)")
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

    private static func earlier(_ command: [String], _ change: (inout JobReport.Again) -> Void = { _ in })
        -> JobReport.Again
    {
        var again = JobReport.Again(command: command, directory: "/usr/share")
        (again.options.frames, again.options.testFrames) = ("1-240", "1,240")
        (again.options.to, again.options.memory) = ("/shots/tests_v007", "18GB")
        (again.options.priority, again.options.then) = ("background", "/usr/share/done.sh '{state} now'")
        (again.options.name, again.variables) = ("Night version", ["TOKEN"])
        again.waitsFor = [JobID(3), JobID(4)]
        change(&again)
        return again
    }
    private static func again(_ earlier: JobReport.Again) -> NewRender {
        var draft = NewRender()
        let job = JobReport(
            job: JobID(42), name: earlier.options.name ?? "usual name",
            state: earlier.isSavingFrames == true ? .waiting : .finished, submittedBy: "You",
            addedAt: Date(), command: earlier.command)
        draft.fill(from: job, earlier, path: "/usr/bin:/bin")
        return draft
    }
    private static let blender = ["blender", "-b", "shot 7.blend", "-a"]
    private typealias Change = (
        line: String, earlier: JobReport.Again, change: @Sendable (inout NewRender) -> Void
    )
    private static let changes: [Change] =
        [
            ("bullpen again 42", earlier(blender), { _ in }),
            ("bullpen again 42", earlier(["./all.sh"]) { $0.options = JobOptions() }, { _ in }),
            ("bullpen again 42", earlier(["/old/blender", "-b", "a.blend", "-E", "CYCLES", "-a"]), { _ in }),
            ("bullpen again 42", earlier(["./one.sh", "{frame}", "{into}", "it's"]), { _ in }),
            (
                "bullpen again 42 --to /shots/tests_v008",
                earlier(blender) { $0.nextFolder = "/shots/tests_v008" }, { _ in }
            ),
            (
                "bullpen again 42 --to /shots/c_v003",
                earlier(blender) {
                    ($0.options.to, $0.options.copyTo) = ("/shots/c_v001", "/shots/c_v002")
                    ($0.nextFolder, $0.nextCopies) = ("/shots/c_v003", "/shots/c_v004")
                }, { _ in }
            ),
            (
                "bullpen again 42 --to /shots/c_v004",
                earlier(blender) {
                    ($0.options.to, $0.options.copyTo) = ("/shots/c_v001", "/shots/c_v002")
                    ($0.nextFolder, $0.nextCopies) = ("/shots/c_v003", "/shots/c_v004")
                }, { ($0.folder, $0.copyTo) = ("/shots/c_v004", "/shots/c_v003") }
            ),
            (
                "bullpen again 42 --to /elsewhere --copy-to /copies_v001",
                earlier(blender) { ($0.options.copyTo, $0.nextCopies) = ("/copies_v001", "/copies_v002") },
                { $0.folder = "/elsewhere" }
            ),
            ("bullpen again 42", earlier(blender) { $0.options.name = nil }, { _ in }),
            (
                "bullpen again 42 --name 'usual name' -- blender -b /usr/share/other.blend -a",
                earlier(blender) { $0.options.name = nil }, { $0.scene = "/usr/share/other.blend" }
            ),
            (
                "bullpen again 42 --name Day --frames 10 --then '' --priority automatic --after 4",
                earlier(blender) { $0.options.memory = nil },
                {
                    ($0.name, $0.frames, $0.then, $0.priority) = ("Day", "10", "", .automatic)
                    $0.leaveOutExtras()
                    $0.waitsFor = JobID(4)
                }
            ),
            (
                "bullpen again 42 -- blender -b /usr/share/other.blend -a", earlier(blender),
                { $0.scene = "/usr/share/other.blend" }
            ),
            (
                "cd /usr/share && bullpen again 42 -- ./one.sh {frame} --fast {into}",
                earlier(["./one.sh", "{frame}", "{into}"]), { $0.command = "./one.sh {frame} --fast {into}" }
            ),
        ]

    @Test("An earlier job with changes is the one that its command adds", arguments: changes.indices)
    func again(_ index: Int) throws {
        let (line, earlier, change) = Self.changes[index]
        var draft = Self.again(earlier)
        #expect(draft.name == earlier.options.name ?? "usual name", "also if it is the usual one")
        #expect(draft.source == (earlier.command == Self.blender ? .blender : .command))
        #expect(!draft.hasFrames || draft.testFrames == earlier.options.testFrames)
        change(&draft)
        #expect(try draft.typed() == line)
        var ask = try draft.ask(person, path: path)
        // The service gives the same command the same name.
        if earlier.options.name == nil, !line.contains("--name") { ask.name = nil }
        let (folder, words) = try inShell("cd /usr/share && " + line)
        var typed = try AgainCommand.parse(words).new.ask(
            preset: nil, like: (JobID(42), earlier), environment: ["PATH": path], directory: folder)
        typed.sender = person
        // Both are the same to the service.
        if typed.placement == .automatic { typed.placement = nil }
        #expect(try Wire.encode(typed) == Wire.encode(ask))
        #expect(ask.like == JobID(42) && ask.environment.isEmpty, "the service has the variables and PATH")
    }

    @Test("Without an option that the earlier job had, the command names everything else")
    func lessThanBefore() throws {
        var draft = Self.again(Self.earlier(Self.blender))
        draft.testFrames = ""
        let (_, words) = try inShell(try draft.typed())
        let typed = try NewJob.parse(words)
        #expect(typed.render.testFrames == nil && typed.render.frames == "1-240" && typed.after == [3, 4])
        #expect(typed.variables == ["TOKEN"] && typed.name == "Night version")
        #expect(typed.command == ["blender", "-b", "/usr/share/shot 7.blend", "-a"])
    }

    @Test("What is typed starts where somebody types it, and the earlier job where it ran")
    func againElsewhere() throws {
        let words = ["42", "--then", "./mine.sh {state}", "--to", "new", "--env", "KEY"]
        let ask = try AgainCommand.parse(words).new.ask(
            preset: nil, like: (JobID(42), Self.earlier(Self.blender)),
            environment: ["PATH": "/x", "KEY": "1"], directory: "/here")
        #expect(ask.directory == "/usr/share" && ask.folder == "/here/new" && ask.environment == ["KEY": "1"])
        #expect(ask.afterwards == ["/here/mine.sh", "{state}"] && ask.command == Self.blender)
    }

    @Test("With another folder for the frames, their copies get a new one too, unless somebody names one")
    func copiesOfAgain() throws {
        let earlier = Self.earlier(Self.blender) {
            ($0.options.copyTo, $0.nextCopies) = ("/copies", "/copies_v001")
        }
        func copies(_ words: String...) throws -> String? {
            try AgainCommand.parse(["42"] + words).new.ask(
                preset: nil, like: (JobID(42), earlier), environment: ["PATH": "/x"], directory: "/here"
            ).copyTo
        }
        #expect(try copies() == "/copies" && copies("--to", "/shots/tests_v007/") == "/copies")
        #expect(try copies("--to", "new") == "/copies_v001")
        #expect(try copies("--to", "new", "--copy-to", "/copies") == "/copies")
    }

    @Test("A job that hasn't ended isn't added again into the same folder without a word")
    func folderOfAgain() throws {
        var earlier = Self.earlier(Self.blender) {
            ($0.isSavingFrames, $0.otherFolder, $0.options.to) = (true, "/shots/my shot_v001", nil)
            ($0.options.copyTo, $0.nextCopies) = ("/copies", "/copies_v001")
        }
        var draft = Self.again(earlier)
        #expect(draft.folder.isEmpty && draft.copyTo == "/copies_v001")
        #expect(
            draft.folderNote
                == "Job 42 hasn't ended, so both jobs may save into the same folder unless you choose another one."
        )
        draft.folder = "/shots/other"
        #expect(draft.folderNote == nil)
        draft = Self.again(earlier)
        draft.scene = "/shots/other.blend"
        #expect(draft.folderNote == nil, "another scene has a folder of its own")
        func refusal(_ words: String...) -> String {
            AgainCommand.sameFolder(JobID(42), earlier, typed: ["again", "42"] + words).message
        }
        let why = "Job 42 hasn't ended, so both jobs might save into the same folder. "
        #expect(
            refusal("--frames", "10", "--", "./one.sh", "{frame}")
                == why
                + "To use another one:  bullpen again 42 --frames 10 --to '/shots/my shot_v001' -- ./one.sh {frame}"
        )
        earlier.nextFolder = "/shots/tests_v008"
        #expect(refusal() == why + "To use another one:  bullpen again 42 --to /shots/tests_v008")
        (earlier.nextFolder, earlier.otherFolder) = (nil, nil)
        #expect(refusal() == why + "Name another one with --to")
    }

    @Test("A video is filled in only if the form can say all of it")
    func videoAgain() throws {
        var video = NewRender()
        (video.source, video.firstPicture) = (.ffmpeg, "/tmp/100% done/shot_0012.png")
        (video.audio, video.video, video.frameRate) = ("/tmp/sound.wav", "/tmp/none/shot.mov", "23.976")
        let ask = try video.ask(person, path: path)
        let draft = Self.again(.init(command: ask.command, directory: ask.directory))
        #expect(draft.source == .ffmpeg && draft.firstPicture == video.firstPicture)
        #expect(draft.audio == video.audio && draft.video == video.video && draft.frameRate == "23.976")
        for (words, place) in [
            (ask.command + ["-y"], ask.directory), (ask.command, "/"),
            (ask.command.map { $0 == "yuv420p" ? "yuv444p" : $0 }, ask.directory),
        ] {
            let other = Self.again(.init(command: words, directory: place))
            #expect(other.source == .command && other.directory == place)
            #expect(try other.ask(person, path: path).command == words)
        }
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
        form.name = "Opening"
        var options = JobOptions()
        (options.frames, options.memory, options.priority, options.noPauses) = ("1-9", "18GB", "first", true)
        form.apply(options)
        #expect(
            form.scene == "/a.blend" && form.folder == "/out" && form.testFrames.isEmpty && form.everyNth == 1
                && form.name == "Opening"
        )
        #expect(form.priority == .first && !form.allowsPauses && form.further.typed == ["--memory", "18GB"])
        #expect(try form.preset() == options)
        #expect(try form.typed().contains("--memory 18GB"))
        // A command in one piece has no fields for frames. What the preset says is shown and sent all the same.
        (form.source, form.command, form.directory, form.name) = (.command, "./all.sh", "/shot", "")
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
            } == "There's already a file with that name, so choose another one")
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
