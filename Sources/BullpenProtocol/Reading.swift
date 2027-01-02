import BullpenCore
import Foundation

/// What the answers of the service say in words. The app and the command use the same ones.
public enum Reading {
    public static func state(_ job: JobReport) -> String {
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

    public static func frames(_ job: JobReport) -> String? {
        guard let done = job.framesDone, let total = job.framesTotal else { return nil }
        return done == 0 && !job.hasEnded && job.state != .rendering
            ? Words.count(total, "frame") : "\(done) of \(total)"
    }

    /// Test frames that failed on every retry, so that nobody can look at them. Approving a job leaves them out.
    public static func failedTests(_ job: JobReport) -> FrameSet? {
        guard let tests = job.details?.testFrames,
            let failed = job.details?.framesFailed?.intersection(tests),
            !failed.isEmpty
        else { return nil }
        return failed
    }
    /// What approving a job would render: everything but the test frames, which can lie outside the range.
    public static func framesLeft(_ job: JobReport) -> Int {
        if let frames = job.details?.frames, let tests = job.details?.testFrames {
            return frames.subtracting(tests).count
        }
        return max(
            0, (job.framesTotal ?? 0) - (job.framesDone ?? 0) - (job.details?.framesFailed?.count ?? 0))
    }

    /// At the start of a sentence.
    public static func upper(_ words: String) -> String { words.prefix(1).uppercased() + words.dropFirst() }

    /// Not from a person or a plain script, so somebody can answer it with a wish.
    public static func isFromAgent(_ job: JobReport) -> Bool { !["You", "Script"].contains(job.submittedBy) }
    /// A script that waits for its turn in a terminal of its own. Only that terminal can start it again.
    public static func isTurn(_ job: JobReport) -> Bool { job.log == nil }

    public static func basis(_ basis: TimeLeft.Basis) -> String {
        switch basis {
        case .recentFrames: "based on recent frames"
        case .pastRender: "based on its last render"
        case .submitter: "based on the time given with the job"
        default: "estimated"
        }
    }

    public static func timeLeft(_ left: TimeLeft) -> String {
        left.mostSeconds < 0.5 ? "under 1 s" : Words.range(left.leastSeconds, left.mostSeconds)
    }

    /// Render engines the way their own program spells them, and not the way its scripts do.
    public static func engine(_ name: String) -> String {
        switch name {
        case "CYCLES": "Cycles"
        case "BLENDER_EEVEE", "BLENDER_EEVEE_NEXT": "EEVEE"
        case "BLENDER_WORKBENCH": "Workbench"
        default: name
        }
    }

    public static func format(_ name: String) -> String {
        switch name {
        case "OPEN_EXR": "OpenEXR"
        case "OPEN_EXR_MULTILAYER": "OpenEXR, multilayer"
        default: name
        }
    }

    public static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// A large estimate with two digits that mean something, such as "about 6,900".
    public static func about(_ number: Int) -> String {
        guard number >= 100 else { return "about \(number)" }
        let step = pow(10.0, (log10(Double(number))).rounded(.down) - 1)
        return "about \(Int((Double(number) / step).rounded(.down) * step).formatted())"
    }

    public static func energy(_ wattHours: Double) -> String {
        wattHours < 1000
            ? "\(max(1, Int(wattHours.rounded()))) Wh"
            : "\((wattHours / 1000).formatted(.number.precision(.fractionLength(1)))) kWh"
    }

    /// A day as the title above what happened on it.
    public static func dayTitle(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "Yesterday"
        }
        let day = Date.FormatStyle(locale: Locale(identifier: "en_US")).month(.wide).day()
        return date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? day : day.year())
    }

    /// Such as "today at 2:05 PM".
    public static func day(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = time(date)
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "yesterday at \(time)"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
            calendar.isDate(date, inSameDayAs: tomorrow)
        {
            return "tomorrow at \(time)"
        }
        return "\(date.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
    }

    /// Both ends of when something should be done. Days are named only if it isn't today. One, if they read the same.
    public static func finish(_ earliest: Date?, _ latest: Date?, now: Date = Date()) -> (String, String)? {
        guard let earliest, let latest else { return nil }
        func moment(_ date: Date) -> String {
            Calendar.current.isDate(date, inSameDayAs: now) ? time(date) : day(date, now: now)
        }
        return (moment(earliest), moment(latest))
    }
}
