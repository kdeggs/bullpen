import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status", abstract: "Show the queue, or one job.")

    @Argument(help: "The number of a job. Without one, the whole queue is shown.") var job: Int?
    @OptionGroup var common: Common

    func run() async throws {
        let style = Style.usual()
        if let job {
            var report = try await Service.ask(ShowAsk(job: JobID(job)))
            report.details = nil
            if common.json { return try printJSON(report) }
            return Out.line(Self.row(report, style))
        }
        let status = try await Service.ask(StatusAsk())
        if common.json { return try printJSON(status) }
        Out.line(Self.text(status, style))
    }

    static func text(_ status: StatusAsk.Answer, _ style: Style, now: Date = Date()) -> String {
        if status.rendering.isEmpty, status.line.isEmpty, status.ended.isEmpty {
            return "No renders yet. To add one:  bullpen add -- <command>"
        }
        var parts: [String] = []
        func add(_ title: String, _ jobs: [JobReport]) {
            if !jobs.isEmpty {
                parts.append(
                    ([style.bold(title)] + jobs.map { row($0, style, now: now) }).joined(separator: "\n"))
            }
        }
        add("Running", status.rendering)
        add("Waiting", status.line)
        if let finish = status.finish, status.rendering.count + status.line.count > 1 {
            let when = Describe.finish(finish.earliest, finish.latest, now: now)
            let unknown = finish.unknownJobs
            let without =
                unknown == 0
                ? nil
                : "\(Words.count(unknown, "job")) not counted, because nobody knows when \(unknown == 1 ? "it is" : "they are") done"
            let words = [when.map { "Estimated \($0)" }, without].compactMap(\.self)
            parts.append("\(style.bold("Whole queue"))\n  \(words.joined(separator: ". "))")
        }
        if let requests = status.requests, !requests.isEmpty {
            let lines = requests.map { "  \($0.requestedBy) asks: \(Reading.question($0))" }
            parts.append(
                ([style.bold("Waiting for approval")] + lines + [
                    style.dim("  More about them:  bullpen requests")
                ])
                .joined(separator: "\n"))
        }
        add("Recent", Array(status.ended.prefix(5)))
        return parts.joined(separator: "\n\n")
    }

    static func row(_ job: JobReport, _ style: Style, now: Date = Date()) -> String {
        let start = "  \(style.dim("\(job.job)".padded(5)))\(style.bold(job.name.padded(18))) "
        let frames = (Reading.frames(job) ?? "").padded(13)
        switch job.state {
        case .rendering:
            let bar = job.framesTotal.map {
                style.bar(Double(job.framesDone ?? 0) / Double(max(1, $0)), width: 20) + "  "
            }
            let left =
                job.timeLeft.map { left in
                    style.bold(Reading.timeLeft(left)) + style.dim(" left")
                        + style.dim(
                            Describe.finish(left.earliestFinish, left.latestFinish, now: now).map {
                                ", \($0)"
                            } ?? "")
                } ?? ""
            return start + (bar ?? "") + frames + left + (job.reason.map { "   " + style.warn($0) } ?? "")
        case .finished:
            let took = job.took.map { Words.length($0) }
            return start + frames + style.good("Completed") + style.dim(took.map { " in \($0)" } ?? "")
        case .failed:
            return start + frames + style.bad("Failed") + style.dim(job.reason.map { ". \($0)" } ?? "")
        case .cancelled:
            return start + frames + style.dim("Cancelled" + (job.reason.map { ". \($0)" } ?? ""))
        default:
            let words = job.reason ?? Reading.state(job)
            let left =
                job.timeLeft.map { left in
                    style.dim(", estimated \(Reading.timeLeft(left))")
                        + style.dim(
                            Describe.finish(left.earliestFinish, left.latestFinish, now: now).map {
                                ", \($0)"
                            } ?? "")
                } ?? (job.state == .waiting ? style.dim(", time unknown") : "")
            return start + frames + (job.state == .waiting ? style.dim(words) : style.warn(words)) + left
        }
    }
}

struct ShowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show", abstract: "Show a job: note, command, output, log and progress.")

    @OptionGroup var job: JobArgument
    @OptionGroup var common: Common

    func run() async throws {
        let report = try await Service.ask(ShowAsk(job: job.id))
        if common.json { return try printJSON(report) }
        Out.line(Self.text(report, .usual()))
    }

    static func text(_ job: JobReport, _ style: Style, now: Date = Date()) -> String {
        let details = job.details
        var lines = [
            "\(style.bold(job.name))   \(style.dim("job \(job.job),")) \(Describe.painted(job, style))"
        ]
        if let reason = job.reason { lines.append("  \(reason)") }
        lines.append("")
        func field(_ name: String, _ text: String?) {
            if let text { lines.append("  \(style.dim(name.padded(14)))\(text)") }
        }
        field("Submitted by", "\(job.submittedBy), \(Reading.day(job.addedAt, now: now))")
        field("Note", job.note)
        field("Command", quoted(job.command))
        field("Output", job.folder?.tilde)
        if let details = job.details {
            let left = details.bytesLeft.flatMap { $0 > 0 ? ", about \(Words.disk($0)) to come" : nil }
            field("Size", details.bytes.map { Words.disk($0) + (left ?? "") })
            field("GPU energy", details.gpuWattHours.map { "about \(Reading.energy($0)), estimated" })
            field("Then", details.afterwards.map(CommandLineText.quoted))
            field(
                "Copies",
                details.copies.map {
                    "\($0.frames) checked in \($0.folder.tilde)"
                        + ($0.framesLeft > 0 ? ", \($0.framesLeft) to come" : "")
                })
        }
        field("Program log", job.log?.tilde)
        lines.append("")
        if let frames = Reading.frames(job) {
            var text = "\(frames)\(job.framesDone ?? 0 > 0 ? " rendered" : "")"
            if let failed = details?.framesFailed { text += ", " + style.bad("failed: \(failed)") }
            field("Frames", text)
        }
        if let times = details?.frameTimes, !times.isEmpty {
            let average = times.map(\.seconds).reduce(0, +) / Double(times.count)
            field("Render time", "\(Words.clock(average)) per frame on average")
        }
        field("Test frames", details?.testFrames.map { "\($0)" })
        field("Not checked", details?.framesUnchecked.map { "\($0), because Bullpen can't read this format" })
        field(
            "GPU reset",
            details?.framesDuringReset.map {
                style.warn("Look at \($0.count == 1 ? "frame" : "frames") \($0)")
                    + ". The GPU was reset while \($0.count == 1 ? "it was" : "they were") rendering"
            })
        if let scene = details?.scene {
            let size = scene.width.flatMap { width in scene.height.map { "\(width) × \($0)" } }
            let about = [
                scene.program, scene.engine.map(Reading.engine), size, scene.samples.map { "\($0) samples" },
                scene.format.map(Reading.format),
            ]
            let words = about.compactMap { $0 }.joined(separator: ", ")
            field("Scene", words.isEmpty ? nil : words)
            if let changed = scene.changedAt {
                field(
                    "Scene file",
                    style.warn("Changed \(Reading.day(changed, now: now))")
                        + ". The render uses the version it loaded")
            }
            if let older = scene.olderFrames {
                field("Older scene", "Frames \(older) were rendered from an earlier version")
            }
            if let count = scene.uncheckedFiles {
                field(
                    "Linked files",
                    "\(Words.count(count, "file")) couldn't be read, so changes in \(count == 1 ? "it" : "them") go unnoticed"
                )
            }
        }
        field("Memory", details?.memoryBytes.map { "up to \(Words.memory($0))" })
        field(
            "Time left",
            job.timeLeft.map { "Estimated \(Reading.timeLeft($0)), \(Reading.basis($0.basedOn))" })
        field(
            "Finish",
            Describe.finish(job.timeLeft?.earliestFinish, job.timeLeft?.latestFinish).map {
                "Estimated \($0)"
            })
        field("Slower", job.timeLeft?.slowdown.map(style.warn))
        field("Priority", job.placement?.description)
        field("Waits for", details?.waitsFor.map { $0.map { "job \($0)" }.joined(separator: ", ") })
        field("Next", details?.pausesFor.map { "Pauses after this frame for job \($0)" })
        for warning in details?.warnings ?? [] { field("Warning", style.warn(warning)) }
        let help = next(for: job)
        if !help.isEmpty { lines.append("") }
        for (what, command) in help { lines.append("\(style.dim((what + ":").padded(18)))\(command)") }
        while lines.last == "" { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// What usually comes next, ready to copy.
    static func next(for job: JobReport) -> [(String, String)] {
        let id = job.job
        let log = ("Read the log", "bullpen log \(id)")
        return switch job.state {
        case .rendering: [("Follow the log", "bullpen log \(id) --follow")]
        case .needsApproval: [("Approve", "bullpen approve \(id)")]
        // A script in a terminal of its own can only be started there.
        case .cancelled where job.log == nil, .failed where job.log == nil: [log]
        case .paused, .held, .cancelled: [("Go on", "bullpen resume \(id)"), log]
        case .failed: [log, ("Try again", "bullpen resume \(id)")]
        default: []
        }
    }

    /// A command as it can be typed again.
    static func quoted(_ command: [String]) -> String {
        CommandLineText.quoted(command)
    }
}

struct LogCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "log", abstract: "Read or follow what happened to a job.")

    @OptionGroup var job: JobArgument
    @Flag(name: [.long, .short], help: "Stay, and show new lines as they come.") var follow = false
    @Flag(name: .long, help: "Show what the render program itself printed.") var output = false
    @OptionGroup var common: Common

    func run() async throws {
        if output {
            guard !common.json else {
                throw ValidationError("--output prints what the program printed, and that isn't JSON")
            }
            return try await printOutput()
        }
        if common.json {
            var all = try await Service.ask(LogAsk(job: job.id))
            while all.isCut == true {
                let more = try await Service.ask(LogAsk(job: job.id, after: all.lines.last?.number))
                all = .init(lines: all.lines + more.lines, isCut: more.isCut)
            }
            return try printJSON(all)
        }
        let style = Style.usual()
        var last = try await Follow.print(after: 0, of: job.id, style)
        while follow {
            let report = try await Service.askPatiently(ShowAsk(job: job.id))
            last = try await Follow.print(after: last, of: job.id, style)
            if report.hasEnded { return }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private func printOutput() async throws {
        let report = try await Service.ask(ShowAsk(job: job.id))
        guard let path = report.log, let file = FileHandle(forReadingAtPath: path) else {
            throw Problem(.notPossibleNow, "\(report.name) hasn't printed anything")
        }
        while true {
            while let data = try file.read(upToCount: 64 << 10), !data.isEmpty {
                Out.write(data, to: STDOUT_FILENO)
            }
            guard follow else { return }
            if try await Service.askPatiently(ShowAsk(job: job.id)).hasEnded { return }
            try await Task.sleep(for: .milliseconds(500))
        }
    }
}

struct WaitCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait", abstract: "Return when a job finishes, fails or needs somebody.",
        discussion: """
            Exit codes: 0 completed, 1 failed, 4 needs approval, 5 still running when the time ran out,
            6 cancelled, 7 can't go on until somebody does something.

              bullpen wait 12 --timeout 9m
            """)

    @OptionGroup var job: JobArgument
    @Option(name: .long, help: "Give up after this long, such as 9m. The job goes on.") var timeout: String?
    @OptionGroup var common: Common

    func run() async throws {
        let limit = try timeout.map(seconds)
        let began = ContinuousClock.now
        var lost = 0
        var report: JobReport?
        var circle = await Circle()
        while true {
            do {
                report = try await Service.ask(ShowAsk(job: job.id))
                lost = 0
            } catch let gone as Client.Unreachable where gone == .notRunning && report != nil && lost < 60 {
                // The service restarts by itself, and the job is still there.
                lost += 1
            }
            if let report, let code = ExitCode(for: report) {
                if common.json { try printJSON(report) } else { Out.line(Self.text(report, .usual())) }
                throw Ended(code)
            }
            if let report { try circle.check(report, isForScript: common.json) }
            if let limit, (ContinuousClock.now - began) >= .seconds(limit), let report {
                if common.json {
                    try printJSON(report)
                } else {
                    Out.line(Self.stillRunning(report, after: timeout ?? "", limit, .usual()))
                }
                throw Ended(.stillRunning)
            }
            let left = limit.map { Duration.seconds($0) - (ContinuousClock.now - began) } ?? .seconds(2)
            try await Task.sleep(for: max(.milliseconds(50), min(.seconds(2), left)))
        }
    }

    static func text(_ job: JobReport, _ style: Style) -> String {
        var lines = [Describe.end(job, style)]
        if let folder = job.folder { lines.append("  \(style.dim("Output".padded(14)))\(folder.tilde)") }
        if job.state == .needsApproval {
            lines.append("  \(style.dim("Approve".padded(14)))bullpen approve \(job.job)")
        }
        if job.state == .paused || job.state == .held {
            lines.append("  \(style.dim("Go on".padded(14)))bullpen resume \(job.job)")
        }
        if job.state == .failed { lines.append("  \(style.dim("Log".padded(14)))bullpen log \(job.job)") }
        return lines.joined(separator: "\n")
    }

    static func stillRunning(_ job: JobReport, after timeout: String, _ limit: Double, _ style: Style)
        -> String
    {
        var lines = [
            "\(style.warn("Timed out after \(Words.length(limit)).")) \(style.dim("Job \(job.job) is \(Reading.state(job))."))"
        ]
        func field(_ name: String, _ text: String?) {
            if let text { lines.append("  \(style.dim(name.padded(14)))\(text)") }
        }
        field("Why", job.state == .rendering ? nil : job.reason)
        field("Progress", job.framesTotal.map { "\(job.framesDone ?? 0) of \(Words.count($0, "frame"))" })
        field(
            "Time left",
            job.timeLeft.map { "Estimated \(Reading.timeLeft($0)), \(Reading.basis($0.basedOn))" })
        field("Keep waiting", "bullpen wait \(job.job) --timeout \(timeout)")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Changing a job

/// Asks for one change, and says what is true now.
private func change(
    _ job: JobArgument, _ action: ControlAsk.Action, _ who: AsOption, _ why: WhyOption, _ common: Common
) async throws {
    let ask = ControlAsk(job: job.id, action: action, sender: who.sender, why: why.text)
    let report = try await WhyOption.explain(common) { try await Service.ask(ask) }
    if common.json { return try printJSON(report) }
    let style = Style.usual()
    let reason = report.reason.map { " \(style.dim($0 + "."))" } ?? ""
    Out.line("\(style.bold(report.name)): \(Describe.painted(report, style)).\(reason)")
}

struct PauseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pause", abstract: "Pause a job after the frame it is on.")
    @OptionGroup var job: JobArgument
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws { try await change(job, .pause, who, why, common) }
}

struct ResumeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resume",
        abstract: "Go on with a job that is paused, on hold, failed or cancelled. Finished frames stay.")
    @OptionGroup var job: JobArgument
    @Flag(name: .long, help: "Replace files that are in the way. The old ones are kept.") var replace = false
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws { try await change(job, replace ? .resumeReplacing : .resume, who, why, common) }
}

struct StopCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop", abstract: "End a job after the frame it is on.")
    @OptionGroup var job: JobArgument
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws { try await change(job, .stopAfterFrame, who, why, common) }
}

struct CancelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cancel",
        abstract: "End a job right away. The frame it is on is lost, finished frames stay.")
    @OptionGroup var job: JobArgument
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws { try await change(job, .cancel, who, why, common) }
}

struct ApproveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "approve", abstract: "Accept the test frames of a job and render the rest.")
    @OptionGroup var job: JobArgument
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws { try await change(job, .approve, who, why, common) }
}

struct PriorityCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "priority", abstract: "Give a job another place in line.",
        discussion: """
            first         at the next break between frames
            next          as soon as what is running has ended
            after:12      right behind job 12
            background    only when nothing else can use the Mac
            hold          not before somebody resumes it
            automatic     wherever Bullpen thinks best
            """)
    @OptionGroup var job: JobArgument
    @Argument(help: "first, next, after:<job>, background, hold or automatic.") var place: String
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common

    func run() async throws {
        let placement = try typed { try JobOptions.placement(place) }
        let ask = PriorityAsk(job: job.id, placement: placement, sender: who.sender, why: why.text)
        let report = try await WhyOption.explain(common) { try await Service.ask(ask) }
        if common.json { return try printJSON(report) }
        let style = Style.usual()
        let reason = report.reason.map { " \(style.dim($0 + "."))" } ?? ""
        Out.line("\(style.bold(report.name)): \(placement), \(Describe.painted(report, style)).\(reason)")
    }
}

struct NoteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "note", abstract: "Leave a note on a job for whoever picks it up next.")
    @OptionGroup var job: JobArgument
    @Argument(help: "The note. An empty one takes the old one away.") var note: String
    @OptionGroup var who: AsOption
    @OptionGroup var common: Common

    func run() async throws {
        let report = try await Service.ask(NoteAsk(job: job.id, note: note, sender: who.sender))
        if common.json { return try printJSON(report) }
        Out.line(note.isEmpty ? "The note on \(report.name) is gone." : "Noted on \(report.name).")
    }
}
