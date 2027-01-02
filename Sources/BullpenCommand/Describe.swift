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
        case .held: sentences.append("It's on hold.")
        default: break
        }
        if let request = job.request {
            sentences.append(
                "Going ahead of someone else's job needs approval. Request \(request) is waiting for the owner of this Mac."
            )
        }
        if let left = job.timeLeft {
            sentences.append("Estimated \(Reading.timeLeft(left)), \(Reading.basis(left.basedOn)).")
        }
        // At the end, so that nothing runs into the command.
        if job.state == .held { sentences.append("To start it:  bullpen resume \(job.job)") }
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

    /// Where the image of a job is, and the small copy if the file isn't the one any more that was named.
    static func image(_ image: JobImage) -> String {
        let small = "Small copy: \(image.copyFile.tilde)"
        return switch image.original() {
        case .same, .unknown: image.file.tilde
        case .replaced: "\(image.file.tilde), replaced since then. \(small)"
        case .gone: "\(image.file.tilde), no longer there. \(small)"
        }
    }

    /// The files that were saved again before the job started, and what that means.
    static func filesChanged(_ job: JobReport, now: Date = Date()) -> [String] {
        Reading.changes(of: job, start: "The job started with", now: now)
    }

    /// How a job ended, as one line.
    static func end(_ job: JobReport, _ style: Style) -> String {
        let took = job.took.map { " in \(Words.length($0))" } ?? ""
        switch job.state {
        case .finished:
            let frames = job.framesTotal.map { ", \(Words.count($0, "frame"))" } ?? ""
            return "\(style.good("Completed.")) \(style.dim("\(job.name)\(frames)\(took)."))"
        case .failed: return "\(style.bad("Failed.")) \(job.name): \(job.reason ?? "the log may say why")"
        case .cancelled:
            return "\(style.warn("Cancelled.")) \(job.reason.map { "\($0)\n" } ?? "")"
                + style.dim("\(job.name). Finished frames are kept.")
        case .needsApproval:
            let failed = Reading.failedTests(job)
            let ready = (job.details?.testFrames).map { $0.subtracting(failed ?? FrameSet()) }
            let words =
                ready?.isEmpty == true
                ? "No test frame of \(job.name) is ready."
                : "The test frames of \(job.name) are ready\(ready.map { ": \($0)" } ?? "")."
            return "\(style.warn("Needs approval.")) \(style.dim(words))"
                + (failed.map { style.bad(" Failed: \($0).") } ?? "")
        case .paused, .held:
            return
                "\(style.warn("Paused.")) \(job.name)\(job.reason.map { ": \($0)" } ?? " waits until someone resumes it")"
        case .waiting where job.needsAnswer == true:
            // Some reasons begin with the same words.
            let reason = job.reason.map { $0.hasPrefix("Can't start. ") ? String($0.dropFirst(13)) : $0 }
            return "\(style.warn("Can't start.")) \(job.name)\(reason.map { ": \($0)" } ?? "")"
        default: return "\(job.name): \(Reading.state(job))"
        }
    }
}
