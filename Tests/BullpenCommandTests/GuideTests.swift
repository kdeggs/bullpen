import ArgumentParser
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenCommand

@Suite("The guide and the skill for agents")
struct GuideTests {
    /// Every `bullpen …` in the text, as words.
    private static let commands: [[String]] = {
        var found: [[String]] = []
        let inline = GuideCommand.file.matches(of: /`(bullpen [^`]+)`/).map { String($0.1) }
        let blocks = GuideCommand.file.matches(of: /```\n(bullpen (?:.|\n)+?)```/).map {
            String($0.1).replacing("\\\n", with: " ")
        }
        for text in inline + blocks {
            var words: [String] = []
            for match in text.matches(of: /"([^"]*)"|(\S+)/) {
                words.append(String(match.1 ?? match.2 ?? ""))
            }
            found.append(Array(words.dropFirst()))
        }
        return found
    }()

    @Test("Every command and option in it exists", arguments: commands)
    func exists(_ words: [String]) throws {
        let filled = words.map { word in
            switch word {
            case "<job>": "12"
            case "<folder>": "frames"
            case "<command>": word == words.first ? "status" : "render"
            default: word
            }
        }
        #expect(filled.count > 0)
        do { _ = try BullpenCommand.parseAsRoot(filled) } catch {
            // `--help` ends the parsing, and that is fine.
            #expect(
                BullpenCommand.exitCode(for: error).isSuccess,
                "bullpen \(words.joined(separator: " ")): \(error)")
        }
    }

    @Test("It is found, and its header follows the shared format")
    func header() throws {
        #expect(Self.commands.count > 12)
        let parts = GuideCommand.file.split(
            separator: "---\n", maxSplits: 2, omittingEmptySubsequences: false)
        #expect(parts.count == 3 && parts[0].isEmpty)
        let fields = Dictionary(
            uniqueKeysWithValues: parts[1].split(separator: "\n").map { line in
                let pair = line.split(separator: ":", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                return (pair[0], pair[1])
            })
        #expect(fields["name"] == "bullpen")
        #expect(1...1024 ~= fields["description"]?.count ?? 0)
        #expect(GuideCommand.text.hasPrefix("# Bullpen for scripts"))
    }

    @Test("The exit codes in it are the ones the command returns")
    func exitCodes() {
        for (code, words) in [
            (ExitCode.done, "completed"), (.failed, "failed"), (.needsApproval, "needs approval"),
            (.stillRunning, "the wait timed out"), (.cancelled, "cancelled"),
            (.needsSomeone, "needs attention"),
        ] { #expect(GuideCommand.file.contains("- `\(code.rawValue)` \(words)")) }
        #expect(
            GuideCommand.file.contains(
                "exit code \(ExitCode.serviceUnreachable.rawValue), or \(ExitCode.turnFailed.rawValue)"))
        #expect(
            GuideCommand.file.contains(
                "returns \(ExitCode.cancelled.rawValue) and says that the job was cancelled before it started"
            ))
    }
}

@Suite("Feedback drafts")
struct FeedbackTests {
    private let folder = FileManager.default.temporaryDirectory.appending(
        path: "bullpen-\(UUID().uuidString)")

    @Test(
        "Private details are taken out, and ordinary words stay",
        arguments: [
            ("Read /Volumes/Work/films/one.blend twice", "Read [path] twice"),
            ("Saved to ~/Renders/opening.", "Saved to [path]."), ("In shots/one/scene.blend", "In [path]"),
            ("Opened /Volumes/Client Drive/Acme Spot/shot 3.blend first", "Opened [path] first"),
            ("Wrote to ~/Films/Night Bus/out", "Wrote to [path]"),
            ("Look in renders/acme_spot/sh010", "Look in [path]"),
            ("The file title.exr broke, and hero.c4d too", "The file [file] broke, and [file] too"),
            ("Ran `render --all` first", "Ran [command] first"),
            ("I ran blender -b shot.blend -a --python-expr x. It failed", "I ran [command]. It failed"),
            (
                "The Night Bus project, night_bus, NightBus and night-bus-v2",
                "The [project] project, [project], [project] and [project]"
            ),
            ("Ask Sam, sam or sam@example.com", "Ask [name], [name] or [address]"),
            ("Ask Sam Lee or Lee", "Ask [name] or [name]"),
            ("On Sams-MacBook.local and SAM_mac", "On [computer] and [name]"),
            ("Set API_KEY=sk-ant-123456", "Set [variable]"),
            ("Used ghp_abcdefgh12345678 at 192.168.1.20", "Used [key] at [address]"),
            ("See https://example.com/a?b=c now", "See [address] now"),
            ("Pause and/or resume 1/2 of it", "Pause and/or resume 1/2 of it"),
            ("The --frames option takes 1-10, not a file", "The --frames option takes 1-10, not a file"),
            (
                "Turned the list into 14 ranges and passed those",
                "Turned the list into 14 ranges and passed those"
            ),
            ("The same sample count is too low", "The same sample count is too low"),
            (
                "Blender 5.0.1 crashed on frame 95. cp ./x to there.",
                "Blender 5.0.1 crashed on frame 95. [command]."
            ),
            ("git and curl failed. ffmpeg 7.1 cannot do it", "git and curl failed. ffmpeg 7.1 cannot do it"),
            ("Run bullpen turn. It returns 125/3.", "Run bullpen turn. It returns 125/3."),
            (
                "Read/write/execute rights for TIFF/PNG/EXR images",
                "Read/write/execute rights for TIFF/PNG/EXR images"
            ),
            (
                "Ran blender -b shot.blend -a and it crashed at frame 95",
                "Ran [command] and it crashed at frame 95"
            ),
            ("Ran python3 render.py, then `bullpen wait 3`", "Ran [command] then `bullpen wait 3`"),
            (
                "Tried `bullpen add --name opening --frames 1-9 -- blender -b a.blend` twice",
                "Tried `bullpen add --name [name] --frames 1-9 -- [command]` twice"
            ),
            ("api_key=abc123 and token: hunter2 and key: value", "[variable] and [variable] and key: value"),
            ("Sent Bearer abcdef with it", "Sent [key] with it"),
            ("Saved to /Volumes/Client Drive/Acme Spot today", "Saved to [path] today"),
            (
                "Blender is slow to load. The node tree is fine.",
                "Blender is slow to load. The node tree is fine."
            ),
        ])
    func redaction(_ text: String, _ clean: String) {
        let redaction = Redaction(
            project: "/work/Night Bus", user: "sam", fullName: "Sam Lee", host: "Sams-MacBook.local")
        #expect(redaction(text) == clean)
    }

    @Test("A project with an everyday name doesn't take that word out of every sentence")
    func everydayProject() {
        let redaction = Redaction(project: "/work/frames", user: "sam", fullName: "Sam Lee", host: "mac")
        #expect(redaction("Two frames are missing") == "Two frames are missing")
    }

    @Test(
        "Text without spaces doesn't take long", .timeLimit(.minutes(1)),
        arguments: ["a.", "a", "a/", "a_1/", "-a ", "A1", "/a "])
    func longText(_ part: String) {
        let redaction = Redaction(project: "/work/Night Bus", user: "sam", fullName: "Sam Lee", host: "mac")
        let text = String(String(repeating: part, count: Redaction.longest).prefix(Redaction.longest))
        let time = ContinuousClock().measure { _ = redaction("blender " + text) }
        #expect(time < .seconds(3), "\(time)")
    }

    @Test("A made-up name for an agent doesn't become public")
    func publicName() {
        func name(_ sender: Sender) -> String { FeedbackCommand.publicName(of: sender) }
        #expect(
            name(Sender(name: "Codex")) == "Codex"
                && name(Sender(name: "Somebody at a studio")) == "Another agent")
        #expect(name(Sender(name: "You", isPerson: true)) == "A person")
    }

    private func draft(_ title: String) -> Draft {
        Draft(
            number: 0, title: title, tried: "a & b", missing: "c", instead: nil, sender: "Codex",
            versions: "v",
            at: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test("Drafts are numbered, listed newest first, and gone when discarded")
    func drafts() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let box = Drafts(folder: folder)
        #expect(try box.all().isEmpty)
        #expect(try ["one", "two", "three"].map { try box.add(draft($0)).number } == [1, 2, 3])
        try box.remove(2)
        #expect(try box.all().map(\.title) == ["three", "one"])
        #expect(try box.add(draft("four")).number == 4)
        #expect(throws: Problem.self) { try box.find(2) }
    }

    @Test("Opening a draft fills in the form, and posts nothing")
    func issue() throws {
        let url = try draft("Read a list?").issue().absoluteString
        #expect(
            url.hasPrefix(
                "https://github.com/kdeggs/bullpen/issues/new?template=agent-feedback.yml&title=Read%20a%20list?"
            ))
        #expect(url.contains("tried=a%20%26%20b"))
        #expect(try draft("C++").issue().absoluteString.contains("title=C%2B%2B"))
        let form = try String(
            contentsOf: URL(filePath: #filePath).appending(
                path: "../../../.github/ISSUE_TEMPLATE/agent-feedback.yml"
            ).standardized,
            encoding: .utf8)
        for field in ["tried", "missing", "instead", "versions"] { #expect(form.contains("id: \(field)\n")) }
    }
}
