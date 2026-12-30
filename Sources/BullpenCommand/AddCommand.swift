import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation

/// How a job renders. A preset holds the same.
struct RenderOptions: ParsableArguments {
    @Option(
        name: .customLong("to"),
        help: "The output folder. A Blender scene names its own, if you leave this out.")
    var folder: String?
    @Option(
        name: .long,
        help:
            "A second folder, for example on another drive. Every finished frame is copied there and checked."
    )
    var copyTo: String?
    @Option(
        name: .long,
        help:
            "Run this once after a job that has started ends, such as './done.sh {state} {folder}'. {state} is finished, failed or cancelled. It isn't run by a shell, and what it leaves in the background ends with it."
    )
    var then: String?
    @Option(name: .long, help: "The frames to render, such as 1-240, 1,60,120 or 1-100x10.") var frames:
        String?
    @Option(
        name: .long, help: "Render these test frames first, then wait for approval before rendering the rest."
    ) var testFrames: String?
    @Option(name: .long, help: "Render these frames before the rest, after any test frames are approved.")
    var firstFrames: String?
    @Option(name: .long, help: "Render every nth frame before the ones in between, such as 10.") var every:
        Int?
    @Flag(
        name: .long,
        help: "After the frames that come first, run the rest in the background.")
    var restInBackground = false
    @Option(
        name: .long,
        help:
            "Estimated job duration, such as 40s or 2h. Quick jobs can run between frames of a longer render."
    )
    var estimate: String?
    @Option(name: .long, help: "How much memory it needs, such as 18GB, if you know.") var memory: String?
    @Option(name: .long, help: "first, next, background, after:<job>, hold or automatic.") var priority:
        String?
    @Option(name: .long, help: "A note for whoever picks up the job next.") var note: String?
    @Flag(name: .long, help: "The command mostly uses the CPU. It can run alongside a GPU job.") var cpu =
        false
    @Flag(name: .long, help: "The command mostly uses the GPU. Bullpen usually assumes that.")
    var gpu = false
    @Flag(name: .long, help: "Never pause it between frames for another job.") var noPauses = false
    @Flag(name: .long, help: "Replace frames that are in the output folder. The old ones are kept.")
    var replace = false

    var options: JobOptions {
        var options = JobOptions()
        (options.to, options.frames, options.testFrames, options.firstFrames) = (
            folder, frames, testFrames, firstFrames
        )
        (options.copyTo, options.then) = (copyTo, then)
        (options.every, options.restInBackground) = (every, restInBackground ? true : nil)
        (options.estimate, options.memory, options.priority, options.note) = (
            estimate, memory, priority, note
        )
        (options.cpu, options.gpu) = (cpu ? true : nil, gpu ? true : nil)
        (options.noPauses, options.replace) = (noPauses ? true : nil, replace ? true : nil)
        return options
    }
}

/// What `add` and `run` have in common.
struct NewJob: ParsableArguments {
    @Option(name: .long, help: "What to call the job. Usually the name of the scene or script.") var name:
        String?
    @OptionGroup var render: RenderOptions
    @Option(name: .long, help: "Start with the options of this preset. See: bullpen presets") var preset:
        String?
    @Option(
        name: .long,
        help: "Take the options, and the command if there is none, from this job file in the project.")
    var file: String?
    @Option(
        name: .long,
        help: "Wait for this job to end, even if it fails or is cancelled. Repeat for multiple jobs.")
    var after: [Int] = []
    @Option(
        name: .customLong("env"),
        help:
            "Pass this environment variable to the job. Of those in your shell, only PATH is passed on by default."
    )
    var variables: [String] = []
    @Option(
        name: .long,
        help: "Why it should go ahead of somebody else's job. The owner of this Mac reads it and decides.")
    var why: String?
    @OptionGroup var who: AsOption
    @Argument(
        parsing: .postTerminator,
        help: "Your command, after --. With {frame} and {into} in it, it runs once for each frame.")
    var command: [String] = []

    /// With the options of the preset, if there is one. What is typed counts first, then the job file, then the preset.
    func ask() async throws -> AddAsk {
        guard let preset else { return try ask(preset: nil) }
        let known = try await Service.ask(PresetsAsk()).presets
        guard
            let found = known.first(where: { $0.name.localizedCaseInsensitiveCompare(preset) == .orderedSame }
            )
        else {
            let names = known.map(\.name).joined(separator: ", ")
            throw Problem(
                .badRequest,
                "There is no preset \"\(preset)\". "
                    + (names.isEmpty ? "None is saved yet" : "There is \(names)"))
        }
        return try ask(preset: found.options)
    }

    /// A mistake comes with the way to the help of the command, whether it was typed or stands in a file.
    func ask(
        preset: JobOptions?, environment: [String: String] = ProcessInfo.processInfo.environment,
        directory: String = FileManager.default.currentDirectoryPath
    ) throws -> AddAsk {
        try typed { try read(preset: preset, environment: environment, directory: directory) }
    }

    private func read(
        preset: JobOptions?, environment: [String: String], directory: String
    ) throws -> AddAsk {
        var typed = render.options
        typed.name = name
        // A path that is typed starts here, and one in the file beside the file.
        typed.to = typed.to.map { JobOptions.whole($0, in: directory) }
        typed.copyTo = typed.copyTo.map { JobOptions.whole($0, in: directory) }
        var (runsIn, saved) = (directory, preset)
        var command = command
        if let file {
            let path = JobOptions.whole(file, in: directory)
            guard let data = FileManager.default.contents(atPath: path) else {
                throw Problem(.badRequest, "There is no file \(path.tilde)")
            }
            var options: JobOptions
            do { options = try JobOptions(file: data) } catch let problem as Problem {
                throw Problem(problem.code, "\(path.tilde): \(problem.message)")
            }
            let beside = (path as NSString).deletingLastPathComponent
            options.to = options.to.map { JobOptions.whole($0, in: beside) }
            options.copyTo = options.copyTo.map { JobOptions.whole($0, in: beside) }
            if !command.isEmpty {
                options.then = options.then.map { JobOptions.whole(command: $0, in: beside) }
            }
            if command.isEmpty, let line = options.command {
                do throws(CommandLineText.Problem) { command = try CommandLineText.words(line) } catch {
                    throw Problem(.badRequest, "\(path.tilde): \(error.sentence)")
                }
                runsIn = beside
            }
            saved = options.over(preset)
        }
        guard !command.isEmpty else {
            throw ValidationError(
                "Put your command after two dashes:  bullpen add -- blender -b shot.blend -a")
        }
        var passed = ["PATH": environment["PATH"] ?? "/usr/bin:/bin"]
        for name in variables {
            guard let value = environment[name] else { throw ValidationError("There is no variable \(name)") }
            passed[name] = value
        }
        command = CommandLineText.found(command, path: passed["PATH"] ?? "")
        var ask = AddAsk(command: command, directory: runsIn, environment: passed, sender: who.sender)
        if command.contains(where: { $0.contains("{frame") }) { ask.frameCommand = command }
        try typed.over(saved).apply(to: &ask, in: runsIn)
        ask.waitsFor = after.isEmpty ? nil : after.map { JobID($0) }
        ask.why = why
        return ask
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
        let job = try await Service.ask(try await new.ask())
        if common.json { return try printJSON(job) }
        let style = Style.usual()
        Out.line("\(style.good("Added job \(job.job).")) \(style.dim(Describe.newJob(job)))")
        for warning in job.details?.warnings ?? [] { Out.line(style.warn(warning)) }
    }
}

struct RunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run", abstract: "Queue a command and follow its progress and log.",
        discussion: """
            The service runs the job, so closing this window doesn't stop it. Returns when the job ends or its test frames need
            approval, and in a script also when it needs attention.

              bullpen run -- blender -b opening.blend -a
            """)

    @OptionGroup var new: NewJob
    @OptionGroup var common: Common

    func run() async throws {
        let job = try await Service.ask(try await new.ask())
        if !common.json {
            let style = Style.usual()
            Out.line("\(style.good("Added job \(job.job).")) \(style.dim(Describe.newJob(job)))")
        }
        let end = try await Follow(job: job.job, sender: new.who.sender, isQuiet: common.json).untilItEnds()
        if common.json { try printJSON(end) }
        throw Ended(ExitCode(for: end) ?? .failed)
    }
}
