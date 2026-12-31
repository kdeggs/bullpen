import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation

struct HistoryCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "history", abstract: "Look through all jobs that have ended, newest first.",
        discussion: """
              bullpen history
              bullpen history opening --failed
              bullpen history --by Codex --limit 100

            Jobs that you remove disappear from the queue, the history and search. Their frames aren't deleted, and \
            Bullpen still uses their render times for estimates.

              bullpen history --remove 12
              bullpen history --remove-before 2026-06-30
            """)
    @Argument(help: "Words to look for, or the number of a job.") var words: [String] = []
    enum Result: String, EnumerableFlag {
        case completed, failed, cancelled
        var state: JobReport.State { self == .completed ? .finished : .init(rawValue: rawValue) }
    }
    @Flag(help: "Only jobs that ended this way.") var result: Result?
    @Option(
        name: .long,
        help: ArgumentHelp("Only jobs submitted by this name, such as Codex.", valueName: "sender"))
    var by: String?
    @Option(name: .long, help: "How many to show, up to 1,000.") var limit = 20
    @Option(name: .long, help: ArgumentHelp("Remove one job from the history.", valueName: "job"))
    var remove: Int?
    @Option(
        name: .long,
        help: ArgumentHelp("Remove all jobs that ended before a day.", valueName: "yyyy-mm-dd"))
    var removeBefore: String?
    @Flag(name: .long, help: "Remove without asking.") var yes = false
    @OptionGroup var who: AsOption
    @OptionGroup var common: Common

    func validate() throws {
        guard remove == nil || removeBefore == nil else {
            throw ValidationError("Use --remove or --remove-before, not both.")
        }
        guard remove == nil && removeBefore == nil || words.isEmpty && result == nil && by == nil else {
            throw ValidationError(
                "--remove and --remove-before can't be combined with filters.")
        }
        if let removeBefore, Self.day(removeBefore) == nil {
            throw ValidationError("Write the day like 2026-06-30.")
        }
    }

    /// Its beginning, in the time zone of this Mac.
    static func day(_ text: String, _ calendar: Calendar = .current) -> Date? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard text.count == 10, parts.count == 3, let year = parts[0], let month = parts[1],
            let day = parts[2]
        else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let whole = DateComponents(calendar: gregorian, year: year, month: month, day: day)
        return whole.isValidDate ? whole.date : nil
    }

    func run() async throws {
        if remove != nil || removeBefore != nil {
            var ask = RemoveAsk(
                job: remove.map { JobID($0) }, before: removeBefore.flatMap { Self.day($0) },
                sender: who.sender)
            if !yes {
                ask.onlyCounts = true
                let count = try await Service.ask(ask).jobs
                guard count > 0 else {
                    let nothing = RemoveAsk.Answer(jobs: 0)
                    return common.json ? try printJSON(nothing) : Out.line(Self.text(nothing))
                }
                guard isatty(STDIN_FILENO) == 1 else {
                    throw Problem(
                        .badRequest,
                        "This needs your confirmation. To remove \(Words.count(count, "job")) without asking, use --yes"
                    )
                }
                Out.write(
                    "Remove \(Words.count(count, "job")) from the history? This can't be undone. [y/N] ",
                    to: STDERR_FILENO)
                guard readLine()?.lowercased().hasPrefix("y") == true else {
                    return Out.line("Nothing was removed.")
                }
                ask.onlyCounts = nil
            }
            let answer = try await Service.ask(ask)
            if common.json { return try printJSON(answer) }
            return Out.line(Self.text(answer))
        }
        let answer = try await Service.ask(
            HistoryAsk(
                state: result?.state, submittedBy: by,
                text: words.isEmpty ? nil : words.joined(separator: " "),
                limit: limit))
        if common.json { return try printJSON(answer) }
        Out.line(Self.text(answer, .usual(), isFiltered: result != nil || by != nil || !words.isEmpty))
    }

    static func text(_ answer: RemoveAsk.Answer) -> String {
        answer.jobs == 0
            ? "There was nothing to remove."
            : "\(Words.count(answer.jobs, "job")) removed from the history. Their frames weren't deleted."
    }

    static func text(
        _ answer: HistoryAsk.Answer, _ style: Style, isFiltered: Bool, now: Date = Date()
    ) -> String {
        let jobs = answer.jobs ?? []
        guard !jobs.isEmpty else { return isFiltered ? "No job matches." : "No jobs have ended yet." }
        var lines: [String] = []
        var day = ""
        for job in jobs {
            let its = job.endedAt.map { Reading.dayTitle($0, now: now) } ?? ""
            if its != day {
                if !lines.isEmpty { lines.append("") }
                lines.append(style.bold(its))
                day = its
            }
            lines.append(StatusCommand.row(job, style, now: now) + style.dim("   \(job.submittedBy)"))
        }
        let more = answer.count - jobs.count
        if more > 0 {
            lines += [
                "",
                style.dim(
                    "  \(Words.count(more, "older job")). "
                        + (jobs.count < 1000
                            ? "To see more, use --limit, up to 1,000" : "To see them, add words or --by")
                ),
            ]
        }
        return lines.joined(separator: "\n")
    }
}
