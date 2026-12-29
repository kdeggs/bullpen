import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation

/// A job by its number, or the folder it rendered into.
struct JobOrFolder: ParsableArguments {
    @Argument(help: "The number of a job, or the folder with its frames.") var target: String

    var job: JobID? { Int(target).map { JobID($0) } }
    var folder: String? {
        job == nil ? JobOptions.whole(target, in: FileManager.default.currentDirectoryPath) : nil
    }
}

struct RerenderCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rerender", abstract: "Render chosen frames again.",
        discussion: """
            No other frame changes. Each of these stays as it is until its new version is whole, and the one before is kept
            in the hidden .bullpen folder beside the frames.

              bullpen rerender ~/Renders/opening 95,143
              bullpen rerender 12 --marked
            """)
    @OptionGroup var target: JobOrFolder
    @Argument(help: "The frames, such as 95 or 95,140-145.") var frames: String?
    @Flag(name: .long, help: "The frames that are marked.") var marked = false
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common

    func run() async throws {
        guard (frames != nil) != marked else {
            throw ValidationError("Say which frames to render again, or use --marked")
        }
        let ask = RerenderAsk(
            job: target.job, folder: target.folder,
            frames: try frames.map { try JobOptions.frames($0, "Frames") },
            sender: who.sender, why: why.text)
        let report = try await WhyOption.explain(common) { try await Service.ask(ask) }
        if common.json { return try printJSON(report) }
        let style = Style.usual()
        let again =
            report.details?.framesAgain.map { "\($0.count == 1 ? "Frame" : "Frames") \($0)" } ?? "The frames"
        Out.line(
            "\(style.bold(report.name)): \(again) will render again, \(Describe.painted(report, style)).")
    }
}

struct MarkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mark", abstract: "Mark frames to render again later.",
        discussion: """
              bullpen mark 12 95,143
              bullpen mark 12 95 --off
              bullpen mark 12              shows the marked frames
            """)
    @OptionGroup var target: JobOrFolder
    @Argument(help: "The frames, such as 95 or 95,140-145.") var frames: String?
    @Flag(name: .long, help: "Take the marks away, from all frames if none are named.") var off = false
    @OptionGroup var who: AsOption
    @OptionGroup var common: Common

    func run() async throws {
        let ask = MarkAsk(
            job: target.job, folder: target.folder,
            frames: try frames.map { try JobOptions.frames($0, "Frames") },
            isMarked: off ? false : frames == nil ? nil : true, sender: who.sender)
        let answer = try await Service.ask(ask)
        if common.json { return try printJSON(answer) }
        let style = Style.usual()
        guard !answer.marked.isEmpty else {
            return Out.line("\(style.bold(answer.name)): no frames are marked.")
        }
        Out.line("\(style.bold(answer.name)): marked \(answer.marked)")
        Out.line(style.dim("To render them again:  bullpen rerender \(answer.job) --marked"))
    }
}
