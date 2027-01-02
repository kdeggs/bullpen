import BullpenCore
import BullpenProtocol
import Darwin
import Foundation

/// Notices when a script waits for a job that can only start once the script itself has ended.
struct Circle {
    private let own: JobID?
    private var since: ContinuousClock.Instant?

    init() async { self.init(own: await Service.jobAround()) }
    init(own: JobID?) { self.own = own }

    /// - Parameter isForScript: Whether the job is printed as JSON, as it is after any other wait.
    mutating func check(_ report: JobReport, isForScript: Bool) throws {
        guard isClosed(report) else { return }
        explain(report)
        if isForScript { try printJSON(report) }
        throw Ended(.needsSomeone)
    }

    func explain(_ report: JobReport) {
        guard let own else { return }
        Out.aside(
            "Job \(report.job) can only start after job \(own), and this script is part of job \(own), so it would wait forever.\n"
                + "Job \(report.job) is still in the queue. Inside a job, start the command directly or with bullpen turn."
        )
    }

    /// Whether the job has waited for the one around this script for so long that nothing else will end it.
    mutating func isClosed(_ report: JobReport, now: ContinuousClock.Instant = .now) -> Bool {
        guard let own, report.behind?.contains(own) == true else {
            since = nil
            return false
        }
        since = since ?? now
        // Something that only has to be measured first goes on by itself after a moment.
        return now - since! > .seconds(10)
    }
}

/// Stays with a job until it ends or needs someone.
///
/// In a terminal window it draws the progress and listens to a few keys. Anywhere else it writes the log, line by line.
struct Follow {
    let job: JobID
    let sender: Sender
    var isQuiet = false

    /// Throws `Ended` when the person leaves. The job goes on.
    func untilItEnds() async throws -> JobReport {
        // One that runs in the background with & must leave the window to the shell.
        let isLive = !isQuiet && isInForeground && Style.usual().isColored
        let keys = isLive ? Keys() : nil
        defer { keys?.restore() }
        let screen = Screen()
        var last = 0
        var circle = await Circle()
        while true {
            let report = try await Service.askPatiently(ShowAsk(job: job))
            if isLive {
                screen.draw(Self.picture(of: report, .usual()))
            } else if !isQuiet {
                last = try await Self.print(after: last, of: job, .usual())
            }
            // Somebody who watches can press a key to go on. Nobody can do that in a script.
            if let code = ExitCode(for: report), !(isLive && code == .needsSomeone) {
                if !isLive, !isQuiet { last = try await Self.print(after: last, of: job, .usual()) }
                // Without the picture, the last line of the log has said it already.
                if isLive { Out.line("\n" + Describe.end(report, .usual())) }
                return report
            }
            try circle.check(report, isForScript: isQuiet)
            for _ in 0..<10 {
                if let key = keys?.next() { try await act(on: key, report) }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func act(on key: Character, _ report: JobReport) async throws {
        func control(_ action: ControlAsk.Action) async {
            _ = try? await Service.ask(ControlAsk(job: job, action: action, sender: sender))
        }
        switch key {
        case "p": await control(report.state == .paused ? .resume : .pause)
        case "s": await control(.stopAfterFrame)
        case "q", "\u{3}", "\u{4}":
            Out.line(
                "\nThe job keeps running. To follow it again:  bullpen log \(job) --follow")
            // Whatever comes next in a script must not take it for finished.
            throw key == "\u{3}" ? Ended(code: 128 + SIGINT) : Ended(.stillRunning)
        default: break
        }
    }

    /// Writes the new lines of the log, and returns the number of the last one.
    static func print(after number: Int, of job: JobID, _ style: Style) async throws -> Int {
        var last = number
        while true {
            let answer = try await Service.askPatiently(LogAsk(job: job, after: last))
            for line in answer.lines { Out.line(text(of: line, style)) }
            last = answer.lines.last?.number ?? last
            if answer.isCut != true { return last }
        }
    }

    static func text(of line: LogAsk.Line, _ style: Style) -> String {
        let time = line.at.formatted(
            .verbatim(
                "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: .current))
        let words =
            switch line.kind {
            case "failed", "set_aside": style.bad(line.text)
            case "retry", "blocked", "changed", "needs_approval": style.warn(line.text)
            case "finished": style.good(line.text)
            default: line.text
            }
        return "\(style.dim(time))  \(words)"
    }

    static func picture(of job: JobReport, _ style: Style) -> [String] {
        let details = job.details
        var about: [String] = []
        if let scene = details?.scene {
            about = [scene.program, scene.engine.map(Reading.engine)].compactMap { $0 }
            if let width = scene.width, let height = scene.height { about.append("\(width) × \(height)") }
            if let samples = scene.samples { about.append("\(samples) samples") }
        }
        var lines = ["", "\(style.bold(job.name))   \(style.dim(about.joined(separator: ", ")))"]
        if let done = job.framesDone, let total = job.framesTotal, total > 0 {
            lines.append("\(style.bar(Double(done) / Double(total), width: 48))  \(done) of \(total)")
        }
        if let times = details?.frameTimes, times.count >= 3 {
            let seconds = times.map(\.seconds)
            lines.append("")
            lines.append(style.dim(style.columns(seconds, width: 60)))
            if let fast = times.min(by: { $0.seconds < $1.seconds }),
                let slow = times.max(by: { $0.seconds < $1.seconds })
            {
                let average = seconds.reduce(0, +) / Double(seconds.count)
                lines.append(
                    "\(style.dim("Average")) \(Words.clock(average))   \(style.dim("Fastest")) \(Words.clock(fast.seconds)) "
                        + "\(style.dim("frame \(fast.frame)"))   \(style.dim("Slowest")) \(Words.clock(slow.seconds)) "
                        + style.dim("frame \(slow.frame)"))
            }
        }
        lines.append("")
        if job.state == .rendering, let current = details?.current {
            var text = style.bold("Frame \(current.frame)")
            if let sample = current.sample, let samples = current.samples, sample > 0 {
                text += style.dim(", sample \(sample) of \(samples)")
            }
            lines.append(text + (job.reason.map { "   " + style.warn($0) } ?? ""))
        } else {
            lines.append("\(Describe.painted(job, style))\(job.reason.map { ". \($0)" } ?? "")")
        }
        if let left = job.timeLeft {
            lines.append(
                "\(style.bold("Estimated \(Reading.timeLeft(left)) left"))\(style.dim(", \(Reading.basis(left.basedOn))"))"
            )
        }
        if let left = job.timeLeft {
            let finish = Describe.finish(left.earliestFinish, left.latestFinish)
            if let finish { lines.append(style.dim("Estimated \(finish)")) }
            if let slowdown = left.slowdown { lines.append(style.warn(slowdown)) }
        }
        for line in Describe.filesChanged(job) { lines.append(style.warn(line)) }
        let pause = job.state == .paused ? "resume" : "pause"
        lines += [
            "",
            "\(style.bold("p")) \(style.dim(pause))   \(style.bold("s")) \(style.dim("stop after this frame"))   "
                + "\(style.bold("q")) \(style.dim("leave, the job keeps running"))",
        ]
        return lines
    }
}

/// Draws over what it drew last.
private final class Screen {
    private var height = 0

    func draw(_ lines: [String]) {
        var size = winsize()
        let width = ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0 ? Int(size.ws_col) : 80
        // A line that wraps would leave a part of itself behind.
        let up = height > 0 ? "\u{1B}[\(height)A\r" : ""
        Out.write(
            up + "\u{1B}[J" + lines.map { Self.cut($0, to: width) }.joined(separator: "\n") + "\n",
            to: STDOUT_FILENO)
        height = lines.count
    }

    /// Counts only what can be seen, so that a color is never cut in half.
    static func cut(_ line: String, to width: Int) -> String {
        var (result, seen, isCode) = ("", 0, false)
        for character in line {
            if character == "\u{1B}" { isCode = true }
            if isCode {
                result.append(character)
                if character == "m" { isCode = false }
            } else if seen < width {
                result.append(character)
                seen += 1
            }
        }
        return result
    }
}

/// Single keys, without Return.
private final class Keys {
    private var usual = termios()

    init() {
        tcgetattr(STDIN_FILENO, &usual)
        var raw = usual
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        withUnsafeMutableBytes(of: &raw.c_cc) {
            $0[Int(VMIN)] = 0
            $0[Int(VTIME)] = 0
        }
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    }
    func restore() { tcsetattr(STDIN_FILENO, TCSANOW, &usual) }

    func next() -> Character? {
        var byte: UInt8 = 0
        return read(STDIN_FILENO, &byte, 1) == 1 ? Character(UnicodeScalar(byte)) : nil
    }
}
