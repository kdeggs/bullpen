import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation

/// What `add` and `run` have in common.
struct NewJob: ParsableArguments {
    @Option(name: .long, help: "What to call the job. Usually the name of the scene or script.") var name:
        String?
    @Option(
        name: .customLong("to"),
        help: "The output folder. A Blender scene names its own, if you leave this out.")
    var folder: String?
    @Option(name: .long, help: "The frames to render, such as 1-240, 1,60,120 or 1-100x10.") var frames:
        String?
    @Option(name: .long, help: "Render these first, then wait for approval.") var testFrames: String?
    @Option(name: .long, help: "Render these first, for an early look at the whole shot.") var firstFrames:
        String?
    @Option(
        name: .long,
        help: "How long the job takes, such as 40s or 2h, if you know. Lets quick jobs go in between.")
    var estimate: String?
    @Option(name: .long, help: "How much memory it needs, such as 18GB, if you know.") var memory: String?
    @Option(name: .long, help: "Start only after this job has ended. Can be given more than once.") var after:
        [Int] = []
    @Option(name: .long, help: "first, next, background, after:<job>, hold or automatic.") var priority:
        String?
    @Option(
        name: .customLong("env"), help: "Pass on this variable of yours. Only PATH is passed on otherwise.")
    var variables: [String] = []
    @Option(name: .long, help: "A note for whoever picks up the job next.") var note: String?
    @Option(
        name: .long,
        help: "Why it should go ahead of somebody else's job. The owner of this Mac reads it and decides.")
    var why: String?
    @Flag(name: .long, help: "It mostly uses the CPU, so it can run beside a GPU job.") var cpu = false
    @Flag(name: .long, help: "It mostly uses the GPU. That is what Bullpen expects, except for ffmpeg.")
    var gpu = false
    @Flag(name: .long, help: "Never pause it between frames for another job.") var noPauses = false
    @Flag(name: .long, help: "Replace frames that are in the output folder. The old ones are kept.")
    var replace = false
    @OptionGroup var who: AsOption
    @Argument(
        parsing: .postTerminator,
        help: "Your command, after --. With {frame} and {into} in it, it runs once for each frame.")
    var command: [String] = []

    func ask(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directory: String = FileManager.default.currentDirectoryPath
    ) throws -> AddAsk {
        guard !command.isEmpty else {
            throw ValidationError(
                "Put your command after two dashes:  bullpen add -- blender -b shot.blend -a")
        }
        guard !(cpu && gpu) else { throw ValidationError("Choose either --cpu or --gpu") }
        var passed = ["PATH": environment["PATH"] ?? "/usr/bin:/bin"]
        for name in variables {
            guard let value = environment[name] else { throw ValidationError("There is no variable \(name)") }
            passed[name] = value
        }
        let command = Self.found(command, path: passed["PATH"] ?? "")
        var ask = AddAsk(command: command, directory: directory, environment: passed, sender: who.sender)
        if command.contains(where: { $0.contains("{frame") }) { ask.frameCommand = command }
        ask.name = name
        ask.folder = folder.map { Self.whole($0, in: directory) }
        ask.frames = try frames.map { try Self.frames($0, "--frames") }
        ask.testFrames = try testFrames.map { try Self.frames($0, "--test-frames") }
        ask.firstFrames = try firstFrames.map { try Self.frames($0, "--first-frames") }
        ask.expectedSeconds = try estimate.map(seconds)
        ask.memoryBytes = try memory.map { try Self.memory($0) }
        ask.waitsFor = after.isEmpty ? nil : after.map { JobID($0) }
        ask.placement = try priority.map(Self.placement)
        ask.workload = cpu ? .cpu : gpu ? .gpu : nil
        ask.allowPauses = noPauses ? false : nil
        ask.replaces = replace ? true : nil
        ask.note = note
        ask.why = why
        return ask
    }

    /// Blender for Mac is an app and usually not in the `PATH`, so `blender` alone finds it in Applications too.
    static func found(
        _ command: [String], path: String,
        applications: [String] = ["/Applications", NSHomeDirectory() + "/Applications"]
    ) -> [String] {
        let files = FileManager.default
        guard command.first == "blender",
            !path.split(separator: ":").contains(where: { files.isExecutableFile(atPath: "\($0)/blender") }),
            let app = applications.map({ $0 + "/Blender.app/Contents/MacOS/Blender" })
                .first(where: files.isExecutableFile)
        else { return command }
        return [app] + command.dropFirst()
    }

    static func whole(_ path: String, in directory: String) -> String {
        let path = (path as NSString).expandingTildeInPath
        let whole = path.hasPrefix("/") ? path : directory + "/" + path
        let clean = URL(filePath: whole).standardized.path(percentEncoded: false)
        return clean.count > 1 && clean.hasSuffix("/") ? String(clean.dropLast()) : clean
    }
    static func frames(_ text: String, _ option: String) throws -> FrameSet {
        guard let frames = try? FrameSet(parsing: text), !frames.isEmpty else {
            throw ValidationError("\(option) takes frames such as 1-240, 1,60,120 or 1-100x10")
        }
        return frames
    }
    static func memory(_ text: String) throws -> Int64 {
        guard let bytes = TypedAmount.bytes(text, step: 1024), bytes > 0 else {
            throw ValidationError("\"\(text)\" isn't an amount of memory. Use something like 18GB")
        }
        return bytes
    }
    static func placement(_ text: String) throws -> Placement {
        guard let placement = Placement(text) else {
            throw ValidationError(
                "\"\(text)\" isn't a priority. Use first, next, background, after:<job>, hold or automatic")
        }
        return placement
    }
}

struct AddCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add", abstract: "Add a job to the queue.",
        discussion: """
            The job belongs to Bullpen and goes on when you close this window.

              bullpen add -- blender -b opening.blend -a
              bullpen add --frames 1-240 --to frames -- ./render.sh --frame {frame} --out {into}
            """)

    @OptionGroup var new: NewJob
    @OptionGroup var common: Common

    func run() async throws {
        let job = try await Service.ask(try new.ask())
        if common.json { return try printJSON(job) }
        let style = Style.usual()
        Out.line("\(style.good("Added job \(job.job).")) \(style.dim(Describe.newJob(job)))")
        for warning in job.details?.warnings ?? [] { Out.line(style.warn(warning)) }
    }
}

struct RunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run", abstract: "Run a command with a log, retries and resume, and follow it.",
        discussion: """
            Like add, and it stays with the job until it ends. Closing this window doesn't stop the job.

              bullpen run -- blender -b opening.blend -a
            """)

    @OptionGroup var new: NewJob
    @OptionGroup var common: Common

    func run() async throws {
        let job = try await Service.ask(try new.ask())
        if !common.json {
            let style = Style.usual()
            Out.line("\(style.good("Added job \(job.job).")) \(style.dim(Describe.newJob(job)))")
        }
        let end = try await Follow(job: job.job, sender: new.who.sender, isQuiet: common.json).untilItEnds()
        if common.json { try printJSON(end) }
        throw Ended(ExitCode(for: end) ?? .failed)
    }
}
