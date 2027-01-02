import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status", abstract: "Show the queue, or one job.")

    @Argument(help: "The number of a job. Without it, the whole queue is shown.") var job: Int?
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
        let recent = Array(status.ended.prefix(5))
        let names = Dictionary(grouping: status.rendering + status.line + recent) { $0.name.lowercased() }
        func add(_ title: String, _ jobs: [JobReport]) {
            if !jobs.isEmpty {
                parts.append(
                    ([style.bold(title)]
                        + jobs.map { job in
                            // Versions of one image have the same name, and their notes tell them apart.
                            let isShared = names[job.name.lowercased()]?.count ?? 0 > 1
                            return row(job, style, now: now) + (isShared ? note(job, style) : "")
                        }).joined(separator: "\n"))
            }
        }
        add("Running", status.rendering)
        add("Waiting", status.line)
        if let finish = status.finish, status.rendering.count + status.line.count > 1 {
            // Whoever reads only the first line must not take a part for the whole.
            let when = Reading.finish(finish.earliest, finish.latest, now: now).map { first, last in
                first == last ? "Around \(last)" : "Between \(first) and \(last)"
            }
            let unknown = finish.unknownJobs
            let title =
                when == nil
                ? "No estimate for the queue" : unknown == 0 ? "Estimated finish" : "Partial estimate"
            let without =
                unknown == 0
                ? nil
                : "\(Words.count(unknown, "job")) \(unknown == 1 ? "has" : "have") no estimated finish time"
            let words = [when, without].compactMap(\.self).joined(separator: ". ")
            parts.append("\(style.bold(title))\n  \(words)")
        }
        if let requests = status.requests, !requests.isEmpty {
            let lines = requests.map { "  \($0.requestedBy) asks: \(Reading.question($0))" }
            parts.append(
                ([style.bold("Waiting for approval")] + lines + [
                    style.dim("  View requests with  bullpen requests")
                ])
                .joined(separator: "\n"))
        }
        add("Recent", recent)
        return parts.joined(separator: "\n\n")
    }

    private static func note(_ job: JobReport, _ style: Style) -> String {
        guard let line = job.note?.split(whereSeparator: \.isNewline).first else { return "" }
        return style.dim("   " + (line.count > 50 ? line.prefix(49) + "…" : line))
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
            let words = job.reason ?? Reading.upper(Reading.state(job))
            let left =
                job.timeLeft.map { left in
                    style.dim(". Estimated \(Reading.timeLeft(left))")
                        + style.dim(
                            Describe.finish(left.earliestFinish, left.latestFinish, now: now).map {
                                ", \($0)"
                            } ?? "")
                } ?? (job.state == .waiting && job.needsAnswer != true ? style.dim(". Time unknown") : "")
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
        field("Output folder", job.folder?.tilde)
        field("Image", job.image.map(Describe.image))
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
        for line in Describe.filesChanged(job, now: now) { field("Input", style.warn(line)) }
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
                        + (job.state == .needsApproval
                            ? ". The rest would render from the scene as it is now"
                            : ". The render uses the version it loaded"))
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
        field("Took", job.took.map { Words.length($0) })
        field("Memory", details?.memoryBytes.map { "up to \(Words.memory($0))" })
        field(
            "Time left",
            job.timeLeft.map { "Estimated \(Reading.timeLeft($0)), \(Reading.basis($0.basedOn))" })
        field(
            "Finish",
            Reading.finish(job.timeLeft?.earliestFinish, job.timeLeft?.latestFinish, now: now).map {
                $0 == $1 ? "Estimated around \($0)" : "Estimated between \($0) and \($1)"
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

    /// Files are in the way. The reason says what to do, and resuming alone would only fail again.
    static func isInTheWay(_ job: JobReport) -> Bool {
        job.state == .paused && job.reason?.hasSuffix("bullpen resume \(job.job) --replace") == true
    }

    /// What usually comes next, ready to copy.
    static func next(for job: JobReport) -> [(String, String)] {
        let id = job.job
        let log = ("Read the log", "bullpen log \(id)")
        if isInTheWay(job) { return [log] }
        return switch job.state {
        case .rendering: [("Follow the log", "bullpen log \(id) --follow")]
        case .needsApproval: [("Approve", "bullpen approve \(id)")]
        // A script in a terminal of its own can only be started there.
        case .cancelled where Reading.isTurn(job), .failed where Reading.isTurn(job): [log]
        case .paused, .held, .cancelled: [("Resume", "bullpen resume \(id)"), log]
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
    @Flag(name: [.long, .short], help: "Keep running and show new lines as they come in.") var follow = false
    @Flag(name: .long, help: "Show what the render program printed.") var output = false
    @OptionGroup var common: Common

    func run() async throws {
        if output {
            guard !common.json else {
                throw ValidationError("--output shows what the program printed, which can't be shown as JSON")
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
        commandName: "wait", abstract: "Wait until jobs end or need attention.",
        discussion: """
            Exit codes: 0 completed, 1 failed, 4 test frames need approval, 5 the wait timed out, \
            6 cancelled, 7 needs attention.

              bullpen wait 12 --timeout 9m

            With several jobs, it waits for all of them and returns 0 only if each one completed. Otherwise, the exit \
            code is the first of 7, 4, 1 and 6 that applies to any of them. With --next, it returns as soon as one job \
            ends or needs attention, with the exit code of that job.

              bullpen wait 12 13 14 --next

            If the time is up, it returns 5, or 7 or 4 if one of the jobs already needs attention.

            For several jobs, --json prints an object. Its "jobs" are the reports in the order you typed, and its "rest" \
            has the numbers of the jobs to wait for next, because they haven't ended and don't need attention. With \
            --next, "jobs" has only one report, and "rest" has all the other numbers, although some of them may have \
            ended too.
            """)

    @Argument(help: ArgumentHelp("The number of the job, or of several.", valueName: "job")) var jobs: [Int]
    @Flag(name: .long, help: "Return as soon as one of the jobs ends or needs attention.") var next = false
    @Option(name: .long, help: "Stop waiting after this time, such as 9m. The jobs aren't affected.")
    var timeout: String?
    @OptionGroup var common: Common

    /// What `--json` prints for more than one job.
    struct Several: Codable {
        var jobs: [JobReport]
        /// Those to wait for next. With `--next`, one of them may have ended already.
        var rest: [JobID]
    }

    func run() async throws {
        let limit = try timeout.map(seconds)
        let began = ContinuousClock.now
        let numbers = Self.once(jobs)
        var lost = 0
        var reports: [JobReport] = []
        let own = await Service.jobAround()
        var circles = numbers.map { _ in Circle(own: own) }
        while true {
            do {
                reports = try await Self.reports(on: numbers, before: reports)
                lost = 0
            } catch let gone as Client.Unreachable
                where gone == .notRunning && !reports.isEmpty && lost < 60
            {
                // The service restarts by itself, and the jobs are still there.
                lost += 1
            }
            if let code = Self.code(for: reports, next: next) {
                try say(reports)
                throw Ended(code)
            }
            let closed = reports.indices.filter { circles[$0].isClosed(reports[$0]) }
            // With --next, another job can still end the wait.
            if let first = closed.first, !next || closed.count == reports.count {
                circles[first].explain(reports[first])
                if common.json { try printAll(reports) }
                throw Ended(.needsSomeone)
            }
            if let limit, (ContinuousClock.now - began) >= .seconds(limit) {
                if common.json {
                    try printAll(reports)
                } else {
                    Out.line(
                        Self.stillRunning(reports, after: timeout ?? "", limit, next: next, .usual()))
                }
                throw Ended(Self.codeAfterTimeout(for: reports))
            }
            let left = limit.map { Duration.seconds($0) - (ContinuousClock.now - began) } ?? .seconds(2)
            try await Task.sleep(for: max(.milliseconds(50), min(.seconds(2), left)))
        }
    }

    /// The numbers in the order they were typed, each one once.
    static func once(_ jobs: [Int]) -> [Int] {
        var seen: Set<Int> = []
        return jobs.filter { seen.insert($0).inserted }
    }

    /// Asks for all of them over one connection.
    private static func reports(on numbers: [Int], before: [JobReport]) async throws -> [JobReport] {
        let client = try Service.connect()
        var reports: [JobReport] = []
        for number in numbers {
            do { reports.append(try await client.ask(ShowAsk(job: JobID(number)))) } catch let problem
                as Problem
                where problem.code == .noSuchJob
            {
                // The owner can take a job that has ended off the history while others are still running.
                guard let last = before.first(where: { $0.job == JobID(number) }), last.hasEnded else {
                    throw problem
                }
                reports.append(last)
            }
        }
        return reports
    }

    /// Someone who waits has to hear of a job that needs them, even while the others are still running.
    static func codeAfterTimeout(for reports: [JobReport]) -> ExitCode {
        let codes = reports.map { ExitCode(for: $0) }
        return [.needsSomeone, .needsApproval].first { codes.contains($0) } ?? .stillRunning
    }

    /// How the wait ends, or `nil` if it goes on.
    static func code(for reports: [JobReport], next: Bool) -> ExitCode? {
        let codes = reports.map { ExitCode(for: $0) }
        if next { return codes.lazy.compactMap(\.self).first }
        guard !codes.contains(nil) else { return nil }
        return [.needsSomeone, .needsApproval, .failed, .cancelled, .done].first { codes.contains($0) }
    }

    private func say(_ reports: [JobReport]) throws {
        let first = next ? reports.first { ExitCode(for: $0) != nil } : nil
        if common.json {
            try printAll(reports, only: first)
        } else {
            Out.line(
                Self.text(first.map { [$0] } ?? reports, of: reports.map(\.job), after: timeout, .usual()))
        }
    }

    /// One job prints its report alone.
    private func printAll(_ reports: [JobReport], only first: JobReport? = nil) throws {
        if reports.count == 1 { return try printJSON(reports[0]) }
        try printJSON(Self.several(reports, only: first))
    }
    static func several(_ reports: [JobReport], only first: JobReport? = nil) -> Several {
        Several(
            jobs: first.map { [$0] } ?? reports,
            rest: reports.filter { report in
                first.map { $0.job != report.job } ?? (ExitCode(for: report) == nil)
            }.map(\.job))
    }

    /// What became of the jobs, and how to wait for those that aren't shown.
    static func text(_ shown: [JobReport], of all: [JobID], after timeout: String?, _ style: Style) -> String
    {
        // Scripts often have the same name, so the number says which job it is.
        var lines = shown.map { (all.count > 1 ? numbered($0, style) : "") + text($0, style) }
        let rest = all.filter { job in !shown.contains { $0.job == job } }
        if !rest.isEmpty {
            lines.append("\(style.dim("Wait for the rest:"))  \(again(rest, after: timeout, next: true))")
        }
        return lines.joined(separator: "\n")
    }
    private static func numbered(_ job: JobReport, _ style: Style) -> String {
        "\(style.bold("Job \(job.job)."))  "
    }
    private static func again(_ jobs: [JobID], after timeout: String?, next: Bool) -> String {
        "bullpen wait \(jobs.map(\.description).joined(separator: " "))"
            + (next && jobs.count > 1 ? " --next" : "") + (timeout.map { " --timeout \($0)" } ?? "")
    }

    static func text(_ job: JobReport, _ style: Style) -> String {
        var lines = [Describe.end(job, style)]
        if let folder = job.folder {
            lines.append("  \(style.dim("Output folder".padded(14)))\(folder.tilde)")
        }
        if job.hasEnded { lines += image(of: job, style) }
        for line in Describe.filesChanged(job) {
            lines.append("  \(style.dim("Input".padded(14)))\(style.warn(line))")
        }
        if job.state == .needsApproval {
            lines.append("  \(style.dim("Approve".padded(14)))bullpen approve \(job.job)")
        }
        if job.state == .paused || job.state == .held, !ShowCommand.isInTheWay(job) {
            lines.append("  \(style.dim("Resume".padded(14)))bullpen resume \(job.job)")
        }
        if job.state == .failed { lines.append("  \(style.dim("Log".padded(14)))bullpen log \(job.job)") }
        return lines.joined(separator: "\n")
    }

    static func image(of job: JobReport, _ style: Style) -> [String] {
        job.image.map { ["  \(style.dim("Image".padded(14)))\(Describe.image($0))"] } ?? []
    }

    static func stillRunning(
        _ jobs: [JobReport], after timeout: String, _ limit: Double, next: Bool, _ style: Style
    ) -> String {
        func field(_ name: String, _ text: String) -> String {
            "  \(style.dim(name.padded(14)))\(text)"
        }
        let timedOut = style.warn("Timed out after \(Words.length(limit)).")
        let keepWaiting = field("Keep waiting", again(jobs.map(\.job), after: timeout, next: next))
        func progress(_ job: JobReport) -> [String] {
            [
                job.state == .rendering ? nil : job.reason.map { field("Why", $0) },
                job.framesTotal.map {
                    field("Progress", "\(job.framesDone ?? 0) of \(Words.count($0, "frame"))")
                },
                job.timeLeft.map {
                    field("Time left", "Estimated \(Reading.timeLeft($0)), \(Reading.basis($0.basedOn))")
                },
            ].compactMap(\.self)
        }
        if jobs.count == 1, let job = jobs.first {
            let state = style.dim("Job \(job.job) is \(Reading.state(job)).")
            return (["\(timedOut) \(state)"] + progress(job) + [keepWaiting]).joined(separator: "\n")
        }
        let over = jobs.count { ExitCode(for: $0) != nil }
        let count =
            "\(over == 0 ? "None" : "\(over)") of \(jobs.count) jobs \(over > 1 ? "have ended or need" : "has ended or needs") attention."
        var lines = ["\(timedOut) \(style.dim(count))"]
        for job in jobs {
            if ExitCode(for: job) != nil {
                lines.append(numbered(job, style) + text(job, style))
            } else {
                lines.append("Job \(job.job) is \(Reading.state(job)). \(style.dim("\(job.name)."))")
                lines += progress(job)
            }
        }
        return (lines + [keepWaiting]).joined(separator: "\n")
    }
}

// MARK: - Changing a job

/// Asks for one change, and says what is true now.
private func change(
    _ job: JobArgument, _ action: ControlAsk.Action, _ who: AsOption, _ why: WhyOption, _ common: Common,
    evenIfChanged: Bool = false
) async throws {
    let ask = ControlAsk(
        job: job.id, action: action, sender: who.sender, why: why.text,
        evenIfChanged: evenIfChanged ? true : nil)
    let report = try await WhyOption.explain(common) { try await Service.ask(ask) }
    if common.json { return try printJSON(report) }
    let style = Style.usual()
    let reason = report.reason.map { " \(style.dim($0 + "."))" } ?? ""
    Out.line("\(style.bold(report.name)): \(Describe.painted(report, style)).\(reason)")
}

struct PauseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pause", abstract: "Pause a job after the current frame.")
    @OptionGroup var job: JobArgument
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws { try await change(job, .pause, who, why, common) }
}

struct ResumeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resume",
        abstract:
            "Resume a paused, held, failed or cancelled job. Commands without individual frames restart from the beginning."
    )
    @OptionGroup var job: JobArgument
    @Flag(name: .long, help: "Replace files that are in the way. The previous versions are kept.")
    var replace = false
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws { try await change(job, replace ? .resumeReplacing : .resume, who, why, common) }
}

struct StopCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop", abstract: "End a job after the current frame. It ends as cancelled.")
    @OptionGroup var job: JobArgument
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws { try await change(job, .stopAfterFrame, who, why, common) }
}

struct CancelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cancel",
        abstract: "End a job right away. The current frame is lost, but finished frames are kept.")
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
    @Flag(name: .long, help: "Approve even if the scene has changed since the test frames.")
    var changedScene = false
    @OptionGroup var who: AsOption
    @OptionGroup var why: WhyOption
    @OptionGroup var common: Common
    func run() async throws {
        try await change(job, .approve, who, why, common, evenIfChanged: changedScene)
    }
}

struct PriorityCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "priority", abstract: "Move a job to another place in the queue.",
        discussion: """
            first         another render may pause for it after its current frame
            next          the front of the queue, without pausing what is running
            after:12      right behind job 12 in the queue
            background    only when nothing else can use the Mac
            hold          until someone resumes it
            automatic     Bullpen chooses the place

            To wait for a job to end, add yours with --after 12.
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
        Out.line(
            "\(style.bold(report.name)): \(Describe.painted(report, style)). Priority: \(placement).\(reason)"
        )
    }
}

struct NoteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "note", abstract: "Leave a note on a job for whoever picks it up next.",
        discussion: "It replaces the note that the job has. `bullpen show <job>` shows the current one.")
    @OptionGroup var job: JobArgument
    @Argument(help: "The note. Leave it empty to remove the current one.") var note: String
    @OptionGroup var who: AsOption
    @OptionGroup var common: Common

    func run() async throws {
        let report = try await Service.ask(NoteAsk(job: job.id, note: note, sender: who.sender))
        if common.json { return try printJSON(report) }
        let name = "\(report.name), job \(report.job)"
        Out.line(note.isEmpty ? "Removed the note on \(name)." : "Noted on \(name).")
    }
}
