import BullpenCore
import BullpenProtocol
import Foundation

/// Turns what the service says into sentences. The app says the same things with pictures.
enum Describe {
    static func basis(_ basis: TimeLeft.Basis) -> String {
        switch basis {
        case .recentFrames: "based on recent frames"
        case .pastRender: "based on its last render"
        case .submitter: "based on the time given with the job"
        default: "estimated"
        }
    }

    static func timeLeft(_ left: TimeLeft) -> String { Words.range(left.leastSeconds, left.mostSeconds) }

    /// When it should be done. Days are named only if it isn't today.
    static func finish(_ earliest: Date?, _ latest: Date?, now: Date = Date()) -> String? {
        guard let earliest, let latest else { return nil }
        func moment(_ date: Date) -> String {
            Calendar.current.isDate(date, inSameDayAs: now) ? Clock.time(date) : Clock.day(date, now: now)
        }
        let (first, last) = (moment(earliest), moment(latest))
        return first == last ? "done around \(last)" : "done between \(first) and \(last)"
    }

    static func newJob(_ job: JobReport) -> String {
        var sentences: [String] = []
        switch job.state {
        case .rendering: sentences.append("It is starting now.")
        case .waiting: sentences.append((job.reason ?? "It is waiting") + ".")
        case .held: sentences.append("It is on hold. To start it:  bullpen resume \(job.job)")
        default: break
        }
        if let left = job.timeLeft {
            sentences.append("Estimated \(timeLeft(left)), \(basis(left.basedOn)).")
        }
        return sentences.joined(separator: " ")
    }

    static func state(_ job: JobReport) -> String {
        switch job.state {
        case .held: "on hold"
        case .waiting: "waiting"
        case .rendering: "rendering"
        case .pausedForJob: "paused for another job"
        case .paused: "paused"
        case .needsApproval: "needs approval"
        case .finished: "completed"
        case .failed: "failed"
        case .cancelled: "cancelled"
        default: job.state.rawValue.replacing("_", with: " ")
        }
    }

    static func frames(_ job: JobReport) -> String? {
        guard let done = job.framesDone, let total = job.framesTotal else { return nil }
        return done == 0 && !job.hasEnded && job.state != .rendering
            ? Words.count(total, "frame") : "\(done) of \(total)"
    }

    static func painted(_ job: JobReport, _ style: Style) -> String {
        let word = state(job)
        return switch job.state {
        case .rendering, .finished: style.good(word)
        case .needsApproval, .paused, .pausedForJob, .held: style.warn(word)
        case .failed: style.bad(word)
        default: style.dim(word)
        }
    }

    /// How a job ended, as one line.
    static func end(_ job: JobReport, _ style: Style) -> String {
        var took = ""
        if let start = job.startedAt, let end = job.endedAt {
            took = " in \(Words.length(end.timeIntervalSince(start)))"
        }
        switch job.state {
        case .finished:
            let frames = job.framesTotal.map { ", \(Words.count($0, "frame"))" } ?? ""
            return "\(style.good("Completed.")) \(style.dim("\(job.name)\(frames)\(took)."))"
        case .failed: return "\(style.bad("Failed.")) \(job.name): \(job.reason ?? "the log may say why")"
        case .cancelled:
            return "\(style.warn("Cancelled.")) \(style.dim("\(job.name). Finished frames are kept."))"
        case .needsApproval:
            let tests = job.details?.testFrames.map { "\($0)" } ?? ""
            return "\(style.warn("Needs approval.")) \(style.dim("The test frames of \(job.name) are ready"))"
                + style.dim(tests.isEmpty ? "." : ": \(tests).")
        case .paused, .held:
            return
                "\(style.warn("Paused.")) \(job.name)\(job.reason.map { ": \($0)" } ?? " goes on when somebody resumes it")"
        case .waiting where job.needsAnswer == true:
            return "\(style.warn("Can't start.")) \(job.name)\(job.reason.map { ": \($0)" } ?? "")"
        default: return "\(job.name): \(state(job))"
        }
    }
}
