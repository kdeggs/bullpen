import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation

struct SpaceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "space", abstract: "Show how much disk space the frames of each job take up.",
        discussion: "To move old frames to the Trash:  bullpen trash <job>")
    @OptionGroup var common: Common

    func run() async throws {
        let answer = try await Service.ask(SpaceAsk())
        if common.json { return try printJSON(answer) }
        Out.line(Self.text(answer, .usual()))
    }

    static func text(_ answer: SpaceAsk.Answer, _ style: Style, now: Date = Date()) -> String {
        guard !answer.jobs.isEmpty else { return "No frames yet." }
        let width = answer.jobs.map(\.name.count).max() ?? 0
        var lines = answer.jobs.map { one in
            let ended = one.endedAt.map { Reading.day($0, now: now) } ?? "not ended yet"
            let replaced = one.replacedBytes.map { ", plus \(Words.disk($0)) of previous versions" } ?? ""
            return
                "  \("\(one.job)".padded(5))\((one.bytes > 0 ? Words.disk(one.bytes) : "unknown").padded(10))\(style.bold(one.name.padded(width + 2)))"
                + style.dim("\(Words.count(one.frames, "frame")), \(ended)\(replaced)")
        }
        if let free = answer.freeBytes {
            lines += [
                "",
                "  \("Free".padded(15))\(Words.disk(free))"
                    + (answer.totalBytes.map { " of \(Words.disk($0))" } ?? ""),
            ]
        }
        if let more = answer.framesThatFit {
            lines.append("  \("Room for".padded(15))\(Reading.about(more)) more frames like the last ones")
        }
        return lines.joined(separator: "\n")
    }
}

struct TrashCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trash", abstract: "Move the frames of a job that has ended to the Trash.",
        discussion: """
            This also moves the previous versions of the frames. With --replaced, it moves only those. Files that were \
            changed after rendering are left where they are, and the job stays in the history.
            """)
    @OptionGroup var job: JobArgument
    @Flag(name: .long, help: "Move only previous versions to the Trash.") var replaced = false
    @OptionGroup var who: AsOption
    @OptionGroup var common: Common

    func run() async throws {
        let answer = try await Service.ask(
            TrashAsk(job: job.id, onlyReplaced: replaced ? true : nil, sender: who.sender))
        if common.json { return try printJSON(answer) }
        Out.line(Self.text(answer, onlyReplaced: replaced))
    }

    static func text(_ answer: TrashAsk.Answer, onlyReplaced: Bool) -> String {
        let why = answer.reason.map { "\nNot everything could be moved. \($0)" } ?? ""
        let kept =
            answer.framesKept > 0
            ? "\n\(Words.count(answer.framesKept, "frame")) stayed, because the files have changed or couldn't be moved.\(why)"
            : why
        guard answer.bytes > 0 || answer.frames > 0 else {
            return (kept.isEmpty ? "There was nothing to move." : "Nothing was moved.") + kept
        }
        let what = onlyReplaced ? "Replaced versions" : Words.count(answer.frames, "frame")
        return "\(what) moved to the Trash, \(Words.disk(answer.bytes))." + kept
    }
}
