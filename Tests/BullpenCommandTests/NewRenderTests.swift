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
        return drafts + [own]
    }()

    @Test("Each job is the one that its command adds", arguments: drafts)
    func same(_ draft: NewRender) throws {
        let ask = try draft.ask(person, path: path)
        let (folder, words) = try inShell(try draft.typed())
        var typed = try NewJob.parse(words).ask(environment: ["PATH": path], directory: folder)
        typed.sender = person
        // Every path is whole, so only a command of your own depends on the folder.
        if draft.source == .command {
            #expect(folder == "/usr/share")
        } else {
            typed.directory = ask.directory
        }
        #expect(try Wire.encode(typed) == Wire.encode(ask))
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
        #expect(problem { $0.source = .ffmpeg } == "Choose the first picture of an image sequence")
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
