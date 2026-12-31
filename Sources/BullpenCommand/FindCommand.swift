import ArgumentParser
import BullpenProtocol
import Foundation

struct FindCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "find",
        abstract: "Find jobs by name, submitter, folder or command, and frames by number.",
        discussion: """
            This also finds jobs that ended long ago.

              bullpen find opening
              bullpen find opening 88
            """)
    @Argument(help: "Words to look for, and the number of a frame.") var words: [String]
    @OptionGroup var common: Common

    func run() async throws {
        let answer = try await Service.ask(FindAsk(text: words.joined(separator: " ")))
        if common.json { return try printJSON(answer) }
        Out.line(Self.text(answer, .usual()))
    }

    static func text(_ answer: FindAsk.Answer, _ style: Style, now: Date = Date()) -> String {
        if answer.jobs.isEmpty, answer.frames.isEmpty { return "Nothing matches." }
        var parts: [String] = []
        if !answer.jobs.isEmpty {
            let more =
                answer.isCut == true
                ? [style.dim("  There are more. Add another word to narrow it down")] : []
            parts.append(
                ([style.bold("Jobs")] + answer.jobs.map { StatusCommand.row($0, style, now: now) } + more)
                    .joined(separator: "\n"))
        }
        if !answer.frames.isEmpty {
            let lines = answer.frames.map { one in
                "  \("\(one.job)".padded(5))\(one.name), frame \(one.frame.frame)"
                    + (one.frame.file.map { "\n       \(style.dim($0.tilde))" } ?? "")
            }
            parts.append(([style.bold("Frames")] + lines).joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }
}
