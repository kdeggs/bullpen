import BullpenCore
import BullpenProtocol
import Foundation

/// Turns what the service says into sentences for a terminal.
enum Describe {
    /// When it should be done. Days are named only if it isn't today.
    static func finish(_ earliest: Date?, _ latest: Date?, now: Date = Date()) -> String? {
        guard let (first, last) = Reading.finish(earliest, latest, now: now) else { return nil }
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
        if let request = job.request {
            sentences.append(
                "Going ahead of somebody else's job waits for the owner of this Mac, as request \(request).")
        }
        if let left = job.timeLeft {
            sentences.append("Estimated \(Reading.timeLeft(left)), \(Reading.basis(left.basedOn)).")
        }
        return sentences.joined(separator: " ")
    }

    static func painted(_ job: JobReport, _ style: Style) -> String {
        let word = Reading.state(job)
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
            return "\(style.warn("Cancelled.")) \(job.reason.map { "\($0)\n" } ?? "")"
                + style.dim("\(job.name). Finished frames are kept.")
        case .needsApproval:
            let tests = job.details?.testFrames.map { "\($0)" } ?? ""
            return "\(style.warn("Needs approval.")) \(style.dim("The test frames of \(job.name) are ready"))"
                + style.dim(tests.isEmpty ? "." : ": \(tests).")
        case .paused, .held:
            return
                "\(style.warn("Paused.")) \(job.name)\(job.reason.map { ": \($0)" } ?? " goes on when somebody resumes it")"
        case .waiting where job.needsAnswer == true:
            return "\(style.warn("Can't start.")) \(job.name)\(job.reason.map { ": \($0)" } ?? "")"
        default: return "\(job.name): \(Reading.state(job))"
        }
    }
}
