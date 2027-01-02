import ArgumentParser
import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation

/// How a job renders. A preset holds the same.
struct RenderOptions: ParsableArguments {
    @Option(
        name: .customLong("to"),
        help: "The output folder. Without it, a Blender scene uses its own.")
    var folder: String?
    @Option(
        name: .long,
        help:
            "A second folder, for example on another drive. Bullpen copies every finished frame there and checks the copy."
    )
    var copyTo: String?
    @Option(
        name: .long,
        help:
            "Command to run once a job that has started ends, such as './done.sh {state} {folder}'. {state} is finished, failed or cancelled. It doesn't run in a shell, and anything it starts in the background ends with it. With --copy-to, it waits for the copies, and doesn't run if any are still missing after 7 days."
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
        help: "Once the first frames are done, run the rest in the background.")
    var restInBackground = false
    @Option(
        name: .long,
        help:
            "Estimated job duration, such as 40s or 2h. Quick jobs can run between frames of a longer render."
    )
    var estimate: String?
    @Option(name: .long, help: "Memory the job needs, such as 18GB, if you know it.") var memory: String?
    @Option(name: .long, help: "first, next, background, after:<job>, hold or automatic.") var priority:
        String?
    @Option(name: .long, help: "A note for whoever picks up the job next.") var note: String?
    @Flag(name: .long, help: "For commands that mostly use the CPU, so they can run alongside a GPU job.")
    var cpu =
        false
    @Flag(name: .long, help: "For commands that mostly use the GPU. This is the usual assumption.")
    var gpu = false
    @Flag(name: .long, help: "Never pause this job between frames for another one.") var noPauses = false
    @Flag(
        name: .long,
        help: "Replace frames that are already in the output folder. The previous versions are kept.")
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

/// What a job reads, apart from the files in its command.
struct InputOption: ParsableArguments {
    @Option(
        name: .long,
        help:
            "A file the job reads, such as colors.json or sky.exr. Bullpen tells you if it is saved again before the job starts, as it does for every file in the command that isn't an image, a video or audio. Repeat for multiple files."
    )
    var input: [String] = []

    /// The files as they are now, for the question that adds the job.
    func files(
        of command: [String], in directory: String, earlier: [String] = [],
        from here: String = FileManager.default.currentDirectoryPath
    ) async throws -> [InputFile]? {
        let files = try await Inputs.of(
            command, in: directory, named: input.map { JobOptions.whole($0, in: here) }, earlier: earlier)
        return files.isEmpty ? nil : files
    }
}

/// What `add` and `run` have in common.
struct NewJob: ParsableArguments {
    @Option(
        name: .long,
        help:
            "Name of the job. Defaults to the name of the scene or script. Versions of one image with the same name can be compared in the app."
    ) var name: String?
    @OptionGroup var render: RenderOptions
    @OptionGroup var inputs: InputOption
    @Option(name: .long, help: "Start with the options of this preset. See: bullpen presets") var preset:
        String?
    @Option(
        name: .long,
        help: "Use the options from this job file, and also its command if you don't give one.")
    var file: String?
    @Option(
        name: .long,
        help: "Wait for this job to end, even if it fails or is cancelled. Repeat for multiple jobs.")
    var after: [Int] = []
    @Option(
        name: .customLong("env"),
        help:
            "Pass this environment variable to the job. From your shell, only PATH is passed on by default."
    )
    var variables: [String] = []
    @Option(
        name: .long,
        help: "Reason for going ahead of someone else's job, shown to the owner of this Mac.")
    var why: String?
    @OptionGroup var who: AsOption
    @Argument(
        parsing: .postTerminator,
        help: "Your command, after --. If it contains {frame} and {into}, it runs once for each frame.")
    var command: [String] = []

    /// With the options of the preset, if there is one. What is typed counts first, then the job file, then the preset,
    /// then an earlier job.
    func ask(like earlier: Earlier? = nil) async throws -> AddAsk {
        var ask = try ask(preset: try await savedOptions(), like: earlier)
        ask.inputs = try await inputs.files(
            of: ask.command, in: ask.directory, earlier: earlier?.again.inputs ?? [])
        return ask
    }

    func send(_ ask: AddAsk) async throws -> JobReport {
        let client = try Service.connect()
        let job = try await client.ask(ask)
        Service.warn(client, about: inputs.input.isEmpty ? [] : ["--input"])
        return job
    }

    private func savedOptions() async throws -> JobOptions? {
        guard let preset else { return nil }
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
        return found.options
    }

    typealias Earlier = (job: JobID, again: JobReport.Again)

    /// A mistake comes with the way to the help of the command, whether it was typed or stands in a file.
    func ask(
        preset: JobOptions?, like earlier: Earlier? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directory: String = FileManager.default.currentDirectoryPath
    ) throws -> AddAsk {
        try typed {
            try read(preset: preset, like: earlier, environment: environment, directory: directory)
        }
    }

    private func read(
        preset: JobOptions?, like earlier: Earlier?, environment: [String: String], directory: String
    ) throws -> AddAsk {
        var typed = render.options
        typed.name = name
        // A path that is typed starts here, and one in the file beside the file.
        typed.to = typed.to.map { JobOptions.whole($0, in: directory) }
        typed.copyTo = typed.copyTo.map { JobOptions.whole($0, in: directory) }
        // An earlier job runs in its own folder.
        if earlier != nil { typed.then = typed.then.map { JobOptions.whole(command: $0, in: directory) } }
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
            if !command.isEmpty || earlier != nil {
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
        guard !command.isEmpty || earlier != nil else {
            throw ValidationError(
                "Put your command after two dashes:  bullpen add -- blender -b shot.blend -a")
        }
        let path = environment["PATH"] ?? "/usr/bin:/bin"
        var ask: AddAsk
        if let (job, again) = earlier {
            let isSame = command.isEmpty
            ask = again.ask(
                like: job, isSame ? nil : command, in: isSame ? nil : runsIn, path: path, sender: who.sender)
            saved = (saved ?? JobOptions()).over(again.options(savingTo: typed.over(saved).to))
        } else {
            command = CommandLineText.found(command, path: path)
            ask = AddAsk(
                command: command, directory: runsIn, environment: ["PATH": path], sender: who.sender)
            if command.contains(where: { $0.contains("{frame") }) { ask.frameCommand = command }
        }
        for name in variables {
            guard let value = environment[name] else { throw ValidationError("There is no variable \(name)") }
            ask.environment[name] = value
        }
        try typed.over(saved).apply(to: &ask, in: ask.directory)
        ask.waitsFor = after.isEmpty ? earlier?.again.waitsFor : after.map { JobID($0) }
        ask.why = why
        return ask
    }
}

/// Says that a job is in the queue, and what its sender should know about it.
private func announce(_ job: JobReport) {
    let style = Style.usual()
    Out.line("\(style.good("Added job \(job.job).")) \(style.dim(Describe.newJob(job)))")
    for warning in job.details?.warnings ?? [] { Out.line(style.warn(warning)) }
}

struct AddCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add", abstract: "Add a job to the queue.",
        discussion: """
            Bullpen runs the job in the background, so it continues after you close this window.

              bullpen add -- blender -b opening.blend -a
              bullpen add --frames 1-240 --to frames -- ./render.sh {frame} {into}
            """)

    @OptionGroup var new: NewJob
    @OptionGroup var common: Common

    func run() async throws {
        let job = try await new.send(try await new.ask())
        if common.json { return try printJSON(job) }
        announce(job)
    }
}

struct AgainCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "again", abstract: "Add an earlier job again, with changes if you like.",
        discussion: """
            The new job has the command and all options of the earlier one, along with its PATH and the variables that \
            were passed on with --env. Options you type override them. The note stays with the earlier job, and so does \
            --replace.

            If the earlier job hasn't ended, name another output folder with --to. The copies of the frames then get a new \
            folder too, unless you name one with --copy-to.

              bullpen again 42
              bullpen again 42 --frames 10 --to ~/Renders/opening_v002
            """)

    @OptionGroup var target: JobArgument
    @OptionGroup var new: NewJob
    @OptionGroup var common: Common

    func run() async throws {
        let earlier = try await Service.ask(ShowAsk(job: target.id, again: true))
        guard let again = earlier.again else {
            throw Problem(
                .notPossibleNow,
                "The running Bullpen service is older than this command and can't add a job again. To update it:  bullpen service install"
            )
        }
        let ask = try await new.ask(like: (target.id, again))
        // A preset or a job file may name a folder, too.
        if again.isSavingFrames == true, new.render.options.to == nil, ask.folder == again.options.to {
            throw Self.sameFolder(target.id, again, typed: Array(CommandLine.arguments.dropFirst()))
        }
        let job = try await new.send(ask)
        if common.json { return try printJSON(job) }
        announce(job)
        if let folder = job.folder {
            Out.line("The output folder is \(folder.tilde).")
        } else if earlier.folder != nil {
            Out.line("The frames go to the output folder of the scene.")
        }
        if let copies = ask.copyTo, ask.folder != again.options.to {
            Out.line("Finished frames are copied to \(copies.tilde).")
        }
    }

    /// Why the job needs a folder of its own, with everything that was typed and a folder that is free.
    static func sameFolder(_ job: JobID, _ again: JobReport.Again, typed words: [String]) -> Problem {
        let why = "Job \(job) hasn't ended, so both jobs might save into the same folder. "
        guard let folder = again.nextFolder ?? again.otherFolder else {
            return Problem(.notPossibleNow, why + "Name another one with --to")
        }
        // After two dashes, everything belongs to the command of the job.
        let end = words.firstIndex(of: "--") ?? words.endIndex
        let line = ["bullpen"] + words[..<end] + ["--to", folder] + words[end...]
        return Problem(
            .notPossibleNow, why + "To use another one:  \(CommandLineText.quoted(line))")
    }
}

struct RunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run", abstract: "Queue a command and follow its progress and log.",
        discussion: """
            Bullpen runs the job in the background, so closing this window doesn't stop it. The command returns when the \
            job ends or its test frames need approval. In a script, it also returns when the job needs attention.

              bullpen run -- blender -b opening.blend -a
            """)

    @OptionGroup var new: NewJob
    @OptionGroup var common: Common

    func run() async throws {
        let job = try await new.send(try await new.ask())
        if common.json {
            // The JSON comes when the job has ended, and that is too late to do something about it.
            for warning in job.details?.warnings ?? [] { Out.aside(warning) }
        } else {
            announce(job)
        }
        let end = try await Follow(job: job.job, sender: new.who.sender, isQuiet: common.json).untilItEnds()
        if common.json {
            try printJSON(end)
        } else if end.hasEnded {
            for line in WaitCommand.image(of: end, .usual()) { Out.line(line) }
        }
        throw Ended(ExitCode(for: end) ?? .failed)
    }
}
