import BullpenCore
import BullpenProtocol
import Foundation

/// What only the app says. The words it shares with the command are in `Reading`.
enum Wording {
    /// A range for a narrow column: `2 h 45 to 3 h`, `22 to 26 min`.
    static func shortRange(_ least: Double, _ most: Double) -> String {
        let (low, high) = (Words.length(least), Words.length(most))
        if low == high { return low }
        let (first, last) = (low.split(separator: " "), high.split(separator: " "))
        // The unit is said once, unless that could be read as another time.
        let isSaidLater = first.count > 2 || (first.count == 2 && last.count == 2 && first[1] == last[1])
        return "\(isSaidLater ? first.dropLast().joined(separator: " ") : low) to \(high)"
    }

    static func size(_ width: Int?, _ height: Int?) -> String? {
        guard let width, let height else { return nil }
        return "\(width) × \(height)"
    }

    /// The names people use for common sizes, and the size itself for all others.
    static func shortSize(_ width: Int?, _ height: Int?) -> String? {
        guard let width, let height else { return nil }
        return switch (width, height) {
        case (3840, 2160), (4096, 2160): "4K"
        case (2560, 1440): "1440p"
        case (1920, 1080): "1080p"
        case (1280, 720): "720p"
        default: "\(width) × \(height)"
        }
    }

    /// What renders a job, such as `Cycles, 4K`.
    static func engine(_ job: JobReport) -> String? {
        let parts = [job.engine.map(Reading.engine) ?? job.program, shortSize(job.width, job.height)]
            .compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    static func needs(_ job: JobReport) -> String {
        [
            job.workload.map { $0 == .gpu ? "GPU" : "CPU" },
            job.memoryNeeded.map { Words.memory($0) },
        ].compactMap(\.self).joined(separator: ", ")
    }

    /// The whole question about files that are in the way, without the command, because there is a button for it. A job
    /// can also be paused for something else, such as power, while a frame waits.
    static func filesInTheWay(_ job: JobReport) -> String? {
        let command = ":  bullpen resume \(job.job) --replace"
        guard job.state == .paused, let reason = job.reason, reason.hasSuffix(command) else { return nil }
        return reason.dropLast(command.count) + "."
    }
    /// What the button for replacing them does, if somebody paused the job. While it waits for something else, the service
    /// warns about the frames itself.
    static func framesWaiting(_ job: JobReport) -> String? {
        guard job.state == .paused, job.needsAnswer == true, let frames = job.framesInTheWay else {
            return nil
        }
        let isOne = frames.count == 1
        return
            "\(isOne ? "Frame \(frames) is" : "Frames \(frames) are") rendered, but the output folder already has \(isOne ? "a file with the same name" : "files with the same names"). If you replace \(isOne ? "it, the previous version is" : "them, the previous versions are") kept."
    }

    /// Files that were saved again while the job was waiting, and what it has rendered from.
    static func filesChanged(_ job: JobReport, now: Date = Date()) -> (title: String, text: String)? {
        guard let files = job.details?.filesChanged, !files.isEmpty else { return nil }
        // A job that went on after it had ended may have rendered its image from a later version.
        let hasOneImage =
            job.state == .finished && job.took != nil && (job.image != nil || job.framesDone == 1)
        let sentences = Reading.changes(
            of: job, start: hasOneImage ? "This image was rendered from" : "The job started with", now: now)
        let saved = files.filter { $0.savedAt != nil }
        let named = saved.isEmpty ? files : saved
        let scene = CommandLineText.scene(of: job.command).map { ($0 as NSString).lastPathComponent }
        let (what, were) =
            named.contains { $0.name == scene }
            ? ("The scene", "was") : named.count == 1 ? ("A file", "was") : ("\(named.count) files", "were")
        return (
            "\(what) \(were) \(saved.isEmpty ? "deleted" : "saved again") while this job was waiting",
            sentences.joined(separator: ". ") + "."
        )
    }

    /// What a job is doing, as the line under its name.
    static func activity(_ job: JobReport) -> String {
        if filesInTheWay(job) != nil { return "Paused, because files with the same names already exist" }
        guard job.state == .rendering else {
            let state = Reading.state(job)
            return job.reason ?? state.prefix(1).uppercased() + state.dropFirst()
        }
        if let reason = job.reason { return reason }
        guard let current = job.details?.current else { return "Rendering" }
        let sample =
            current.sample.flatMap { done in current.samples.map { ", sample \(done) of \($0)" } } ?? ""
        return "Rendering frame \(current.frame)\(sample)"
    }

    /// When a job started, how long it has been waiting to, or how long it took. Nothing says how long one has waited that
    /// ran before, or how long one has been running that was interrupted and resumed. The report leaves out how long one
    /// took that was resumed after it had ended.
    static func since(_ job: JobReport, now: Date = Date()) -> (name: String, time: String)? {
        if job.hasEnded { return job.took.map { ("Took", Words.length($0)) } }
        if job.state == .rendering {
            return job.startedAt.map { ("Started", Reading.day($0, now: now)) }
        }
        guard job.startedAt == nil, job.state == .waiting || job.state == .held else { return nil }
        return ("Waiting for", Words.length(now.timeIntervalSince(job.addedAt)))
    }

    static func finish(_ left: TimeLeft, now: Date = Date()) -> String? {
        guard let earliest = left.earliestFinish, let latest = left.latestFinish,
            let (first, last) = Reading.finish(earliest, latest, now: now)
        else { return nil }
        if first == last { return "around \(last)" }
        guard Calendar.current.isDate(earliest, inSameDayAs: latest) else { return "\(first) to \(last)" }
        // Says AM or PM once, and the day only if it isn't today.
        let times = (earliest..<latest).formatted(date: .omitted, time: .shortened)
            .replacing(/\s*–\s*/, with: " to ")
        guard let day = first.range(of: " at ") else { return times }
        return "\(times) \(first[..<day.lowerBound])"
    }

    static func memory(_ mac: MacReport) -> String {
        let used = mac.memoryUsedBytes ?? (mac.memoryTotalBytes - mac.memoryAvailableBytes)
        let (low, high) = (Words.memory(used), Words.memory(mac.memoryTotalBytes))
        let unit = high.split(separator: " ").last ?? ""
        return "\(low.hasSuffix(" \(unit)") ? String(low.dropLast(unit.count + 1)) : low) of \(high)"
    }

    static func battery(_ mac: MacReport) -> String? {
        mac.batteryPercent.map { "\($0)%, \(mac.isOnBattery == true ? "on battery" : "plugged in")" }
    }

    /// Renders that Bullpen leaves alone and waits for.
    static func outside(_ names: [String]) -> String {
        let names = names.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return "Rendering outside Bullpen: \(names)"
    }

    /// For a job without any. One that has ended won't get more.
    static func noFrames(_ job: JobReport?) -> String {
        job?.hasEnded == true ? "No finished frames" : "No finished frames yet"
    }

    /// What somebody loses who cancels a job now. `nil` if that is nothing.
    static func lossOfCancelling(_ job: JobReport) -> String? {
        guard !job.hasEnded else { return nil }
        // Also one that stands still at a checkpoint.
        if Reading.isTurn(job) {
            return job.startedAt == nil
                ? nil
                : "This stops its script. To run it again, start it yourself."
        }
        guard job.state == .rendering || job.isAtWork == true else { return nil }
        return job.framesTotal == nil
            ? "This stops its program right away, and anything it hasn't saved is lost."
            : "You'll lose the frame that's rendering right now. All finished frames are kept, and you can resume the job later."
    }

    static func rerenders(_ job: JobReport) -> String? {
        job.rerenders.map { "Re-render of \(Words.count($0, "frame"))" }
    }

    /// The time left in the queue. A wide range would cut off the name beside it, and then its end says enough.
    static func rowTime(_ left: TimeLeft) -> String {
        let range = shortRange(left.leastSeconds, left.mostSeconds)
        return range.count <= 13 ? range : "up to \(Words.length(left.mostSeconds))"
    }

    /// Who asks, and whose job it is about if it isn't their own.
    static func asker(_ request: ChangeRequest) -> String {
        let asks = "Requested by \(request.requestedBy)"
        return switch request.ownedBy {
        case nil: asks
        case "You": "\(asks), about your job"
        case "Script": "\(asks), about a script's job"
        case request.requestedBy: "\(asks), about a job from another \(request.requestedBy)"
        case let owner?: "\(asks), about a job from \(owner)"
        }
    }

    /// The two answers to a request, each saying what it does.
    static func allows(_ request: ChangeRequest) -> String {
        switch request.kind.action {
        case .pause: "Pause job"
        case .resume: "Resume job"
        case .resumeReplacing: "Replace and resume"
        case .cancel: "Cancel the job"
        case .stopAfterFrame: "Stop after this frame"
        case .approve: "Approve and render the rest"
        case nil where request.kind == .rerender: "Re-render"
        case nil where request.kind == .update: "Install \(request.version ?? "it")"
        case nil where request.kind != .move: "Allow it"
        case nil:
            switch request.placement {
            case .first?, .byHand(.next)?, .byHand(.after)?: "Move ahead"
            case .background?: "Move to background"
            case .byHand(.hold)?: "Put on hold"
            case .automatic?: "Let Bullpen decide"
            case nil: "Allow it"
            }
        }
    }
    static func declines(_ request: ChangeRequest) -> String {
        switch request.kind.action {
        case .cancel: "Keep the job"
        case .stopAfterFrame: "Keep rendering"
        case .pause, .resume, .resumeReplacing: "Leave it as it is"
        case .approve: "Don't approve"
        case nil where request.kind == .update: "Keep \(Bullpen.version)"
        case nil:
            request.kind == .move
                ? "Keep current order" : request.kind == .rerender ? "Keep the frames" : "Decline"
        }
    }

    /// What the frames of a job take, and what the others should add.
    static func size(of details: JobReport.Details?) -> String? {
        guard let bytes = details?.bytes else { return nil }
        guard let left = details?.bytesLeft, left > 0 else { return Words.disk(bytes) }
        return "\(Words.disk(bytes)), about \(Words.disk(left)) to come"
    }

    /// When a job ended, and how if it didn't come to its end.
    static func end(_ job: JobReport) -> String {
        let state = Reading.state(job)
        return [
            job.state == .finished ? nil : state.prefix(1).uppercased() + state.dropFirst(),
            job.endedAt.map { when($0) },
        ].compactMap(\.self).joined(separator: ", ")
    }

    /// The time for today, and the day for anything else.
    static func when(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? Reading.time(date) : date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func percent(_ number: Double) -> String { "\(Int(number.rounded()))%" }
    static func whole(_ number: Double) -> String { "\(Int(number.rounded()))" }

    /// A motion blur of half a frame is a 180° shutter.
    static func shutter(_ part: Double) -> String { "\(whole(part * 360))° shutter" }

    static func path(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func threshold(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...4)).locale(Locale(identifier: "en_US")))
    }
}

/// The headings of the queue: the ones of the ballpark, or plain ones. A screen reader always says the plain ones.
struct Headings: Equatable {
    var isPlain = false
    var running: String { isPlain ? "Running" : "On the mound" }
    var next: String { isPlain ? "Next" : "On deck" }
    var completed: String { isPlain ? "Recent jobs" : "In the books" }
}
