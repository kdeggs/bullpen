import BullpenCore
import BullpenProtocol
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

@testable import BullpenScreens

/// Answers like the service, from a queue that a test makes up.
final class PretendService: Answering {
    struct State {
        var status = StatusAsk.Answer(rendering: [], line: [], ended: [])
        /// Known, but in none of the lists.
        var older: [JobReport] = []
        var details: [JobID: JobReport.Details] = [:]
        var mac = MacReport(system: "macOS 27.1", memoryTotalBytes: 64 << 30, memoryAvailableBytes: 30 << 30)
        var issues = IssuesAsk.Answer(issues: [], days: 7)
        var settings: [SettingsAsk.Setting] = [
            ("gpu-jobs", "1"), ("memory-free", "8GB"), ("disk-free", "50GB"), ("in-use", "one-job"),
            ("hours", "22:00-07:00"), ("battery", "20%"), ("retries", "3"), ("reset-wait", "2m"),
            ("order", "automatic"), ("quick-job", "5m"), ("quick-share", "10m"), ("rerender-flagged", "off"),
            ("keep-replaced", "14d"), ("frames-go-to", "project"), ("folder-names", "name-version"),
            ("look-for-updates", "off"),
        ].map { .init(name: $0, title: $0, value: $1, text: $1) }
        /// Numbers of further lines in every log.
        var frameLines: [Int] = []
        var presets: [Preset] = []
        /// What every job was added with.
        var again: JobReport.Again = {
            var again = JobReport.Again(command: ["blender", "-b", "scene.blend", "-a"], directory: "/tmp")
            (again.options.to, again.nextFolder) = ("/shots/tests_v007", "/shots/tests_v008")
            return again
        }()
        var updates = UpdateReport(version: Bullpen.version, isBuiltFromSource: false, looksDaily: true)
        var plugins: [PluginReport] = []
        /// What the folder has in it that somebody chooses.
        var newPlugin = PluginReport(
            name: "Sample", version: "1.1", programs: ["sampler"], gpu: true, folder: "/tmp/sample")
        var frames: [FramesAsk.Frame] = []
        var space = SpaceAsk.Answer(jobs: [])
        /// Of every frame with an odd number.
        var versions: [VersionsAsk.Version] = []
        var unreachable: Client.Unreachable?
        /// What it speaks. Before 1.2, it overwrites every note.
        var version = ProtocolVersion.current
        /// Since the test frames, as the service finds out when somebody approves them.
        var isSceneChanged = false
        /// What the next change is answered with, instead of being done.
        var refusal: Problem?
        /// How long the answers to some questions take.
        var delays: [String: Duration] = [:]
        var asked: [String] = []
        var changes: [String] = []
    }
    /// A plug-in that is installed already, if a test wants one.
    static let sample = PluginReport(
        name: "Sample", version: "1.0", programs: ["sampler"], gpu: true, folder: "/tmp/plugins/Sample")
    let state: Mutex<State>
    init(_ state: State = State()) { self.state = Mutex(state) }

    var version: ProtocolVersion? { state.withLock { $0.version } }

    func ask<A: Ask>(_ ask: A) async throws -> A.Answer {
        if let delay = state.withLock({ $0.delays[A.name] }) { try? await Task.sleep(for: delay) }
        return try state.withLock { state in
            state.asked.append(A.name)
            if let why = state.unreachable { throw why }
            func job(_ id: JobID) throws -> JobReport {
                let all = state.status.rendering + state.status.line + state.status.ended + state.older
                guard var job = all.first(where: { $0.job == id }) else {
                    throw Problem(.noSuchJob, "There is no job \(id)")
                }
                job.details = state.details[id]
                return job
            }
            let answer: any Codable & Sendable
            switch ask {
            case is StatusAsk: answer = state.status
            case let ask as ShowAsk:
                var report = try job(ask.job)
                if ask.everyFrame != true { report.details?.frameTimes = nil }
                if ask.everyFrame == true { state.asked.append("every frame") }
                if ask.again == true {
                    report.again = state.again
                    report.again?.options.name = report.name
                    if report.folder == nil { report.folder = "/shots/tests_v007" }
                }
                answer = report
            case let ask as MacAsk:
                var mac = state.mac
                if ask.programs != true { mac.programs = nil }
                if ask.history != true { mac.history = nil }
                answer = mac
            case is IssuesAsk: answer = state.issues
            case let ask as SettingsAsk:
                if let refusal = state.refusal { throw refusal }
                if ask.name == "gpu-jobs", ask.sender?.isPerson != true {
                    throw Problem(.needsApproval, "Only the owner raises it")
                }
                if let name = ask.name, let value = ask.value {
                    let index = state.settings.firstIndex { $0.name == name }!
                    (state.settings[index].value, state.settings[index].text) = (value, value)
                    state.changes.append("\(name) \(value)")
                }
                answer = SettingsAsk.Answer(
                    settings: state.settings.filter { ask.name == nil || $0.name == ask.name })
            case let ask as HistoryAsk:
                let all = state.status.ended + state.older
                let version = "\(all.hashValue)"
                let fitting = all.filter { job in
                    (ask.state.map { $0 == job.state } ?? true)
                        && (ask.submittedBy.map { $0 == job.submittedBy } ?? true)
                        && (ask.text ?? "").split(separator: " ").allSatisfy {
                            job.name.localizedStandardContains($0)
                        }
                }
                answer = HistoryAsk.Answer(
                    version: version,
                    jobs: ask.since == version ? nil : Array(fitting.prefix(ask.limit ?? 100)),
                    count: fitting.count,
                    submitters: Set(all.map(\.submittedBy)).sorted())
            case let ask as RemoveAsk:
                if let refusal = state.refusal { throw refusal }
                func goes(_ job: JobReport) -> Bool {
                    ask.job == job.job || ask.before.map { job.endedAt! < $0 } ?? false
                }
                answer = RemoveAsk.Answer(jobs: (state.status.ended + state.older).count(where: goes))
                if ask.onlyCounts != true {
                    state.changes.append("remove " + (ask.job.map { "\($0)" } ?? "older"))
                    state.status.ended.removeAll(where: goes)
                    state.older.removeAll(where: goes)
                }
            case let ask as FindAsk:
                let all = state.status.rendering + state.status.line + state.status.ended + state.older
                var found = FindAsk.Answer(
                    jobs: all.filter { $0.name.localizedStandardContains(ask.text) }, frames: [])
                if let number = Int(ask.text), let job = all.first {
                    found.frames = [
                        .init(
                            job: job.job, name: job.name,
                            frame: .init(
                                frame: number, file: nil, seconds: 60, at: Date(timeIntervalSince1970: 0)))
                    ]
                }
                answer = found
            case let ask as SeriesAsk:
                let name = try job(ask.job).name
                let all = state.status.rendering + state.status.line + state.status.ended + state.older
                answer = SeriesAsk.Answer(
                    jobs: all.filter {
                        $0.name == name && ($0.image != nil || $0.framesTotal == 1 && $0.framesDone == 1)
                    }.sorted { $0.job > $1.job })
            case is SpaceAsk: answer = state.space
            case let ask as TrashAsk:
                if let refusal = state.refusal { throw refusal }
                state.space.jobs.removeAll { $0.job == ask.job }
                state.changes.append("trash \(ask.job)")
                answer = TrashAsk.Answer(frames: 8, bytes: 1, framesKept: 0)
            case let ask as VersionsAsk:
                answer = VersionsAsk.Answer(versions: state.versions.filter { _ in ask.frame % 2 == 1 })
            case let ask as FramesAsk:
                let version = "\(state.frames.hashValue)"
                answer = FramesAsk.Answer(
                    version: version, frames: ask.since == version ? nil : state.frames, framesLeft: 0)
            case let ask as MarkAsk:
                if let refusal = state.refusal { throw refusal }
                for place in state.frames.indices
                where ask.frames?.contains(state.frames[place].frame) == true {
                    state.frames[place].isMarked = ask.isMarked == true ? true : nil
                }
                state.changes.append("mark \(ask.frames ?? FrameSet())")
                answer = MarkAsk.Answer(job: ask.job!, name: "", marked: FrameSet())
            case let ask as RerenderAsk:
                state.changes.append("rerender \(ask.frames ?? FrameSet())")
                answer = try job(ask.job!)
            case let ask as PresetsAsk:
                if let refusal = state.refusal { throw refusal }
                if let name = ask.preset {
                    state.presets.removeAll { $0.name == name }
                    if let options = ask.options { state.presets.append(.init(name: name, options: options)) }
                }
                answer = PresetsAsk.Answer(presets: state.presets)
            case let ask as PluginsAsk:
                if let refusal = state.refusal { throw refusal }
                let new = state.newPlugin
                let old = state.plugins.first { $0.name == new.name }
                if ask.onlyLooks == true {
                    answer = PluginsAsk.Answer(plugins: state.plugins, plugin: new, replaced: old)
                } else {
                    if let folder = ask.add {
                        state.changes.append(
                            "add plug-in \(folder)" + (ask.replaces == true ? ", replacing" : "")
                                + (ask.sender?.isPerson == true ? "" : ", not the owner"))
                        state.plugins = state.plugins.filter { $0.name != new.name } + [new]
                    }
                    if let name = ask.remove {
                        state.changes.append(
                            "remove plug-in \(name)" + (ask.sender?.isPerson == true ? "" : ", not the owner")
                        )
                        state.plugins.removeAll { $0.name == name }
                    }
                    answer = PluginsAsk.Answer(plugins: state.plugins)
                }
            case let ask as LogAsk:
                answer = LogAsk.Answer(
                    lines: [
                        .init(number: 1, at: Date(), kind: "added", text: "Added by Claude Code"),
                        .init(number: 2, at: Date(), kind: "started", text: "Started"),
                    ].filter { $0.number > ask.after ?? 0 }
                        + state.frameLines.filter { $0 > ask.after ?? 0 }.map {
                            .init(number: $0, at: Date(), kind: "frame", text: "Frame \($0) in 1 min")
                        })
            case let ask as PreviewAsk:
                if let refusal = state.refusal { throw refusal }
                var preview = PreviewAsk.Answer(name: "Shot 7", freeDiskBytes: 1_200_000_000_000)
                let queue = (state.status.rendering + state.status.line).map { JobID?.some($0.job) }
                preview.line = ask.job.placement == .first ? [nil] + queue : queue + [nil]
                (preview.sizeBytes, preview.bytesPerFrame) = (7_400_000_000, 31_000_000)
                (preview.startsNow, preview.reason) = (false, "Waiting for Title card to finish")
                preview.pauses = ask.job.placement == .first ? state.status.rendering.first?.job : nil
                preview.afterwardsProblem = ask.job.afterwards.map {
                    "The command for the end of the job needs \(ask.job.directory)/\($0[0]), which doesn't exist. It won't run unless that changes before the job ends"
                }
                answer = preview
            case let ask as AddAsk:
                if let refusal = state.refusal { throw refusal }
                let job = JobReport(
                    job: JobID(77), name: "Shot 7", state: .waiting, submittedBy: ask.sender.name,
                    addedAt: Date(),
                    command: ask.command)
                state.status.line.append(job)
                state.changes.append("add " + CommandLineText.quoted(ask.command))
                answer = job
            case is RequestsAsk: answer = RequestsAsk.Answer(open: state.status.requests ?? [], answered: [])
            case let ask as AnswerRequestAsk:
                if let refusal = state.refusal { throw refusal }
                let request = state.status.requests!.first { $0.id == ask.request }!
                if ask.allows, request.kind.action == .approve, state.isSceneChanged {
                    throw Problem(.sceneChanged, "The scene has changed")
                }
                state.changes.append("\(ask.allows ? "allow" : "decline") request \(ask.request)")
                state.status.requests!.removeAll { $0.id == ask.request }
                if state.status.requests!.isEmpty { state.status.requests = nil }
                answer = request
            case let ask as ControlAsk:
                if let refusal = state.refusal { throw refusal }
                if ask.action == .approve, state.isSceneChanged, ask.evenIfChanged != true {
                    throw Problem(.sceneChanged, "The scene has changed")
                }
                state.changes.append(
                    "\(ask.action.rawValue) \(ask.job)" + (ask.evenIfChanged == true ? " changed" : "")
                        + (ask.why.map { ": \($0)" } ?? ""))
                answer = try job(ask.job)
            case let ask as NoteAsk:
                if let refusal = state.refusal { throw refusal }
                var report = try job(ask.job)
                guard state.version.minor < 2 || ask.replaces == nil || ask.replaces == report.note ?? ""
                else {
                    throw Problem(.noteChanged, "The note has changed")
                }
                report.note = ask.note.isEmpty ? nil : ask.note
                for list in [\StatusAsk.Answer.rendering, \.line, \.ended] {
                    for place in state.status[keyPath: list].indices
                    where state.status[keyPath: list][place].job == ask.job {
                        state.status[keyPath: list][place].note = report.note
                    }
                }
                answer = report
            case let ask as PriorityAsk:
                if let refusal = state.refusal { throw refusal }
                state.changes.append("\(ask.job) \(ask.placement)")
                answer = try job(ask.job)
            case let ask as UpdatesAsk:
                if let refusal = state.refusal { throw refusal }
                if ask.looks == true { state.changes.append("look for updates") }
                if let version = ask.installs {
                    state.changes.append("install \(version)")
                    state.updates.progress = .init(
                        .downloading, version, from: state.updates.version, at: Date())
                }
                if ask.callsOff == true {
                    state.changes.append("cancel update")
                    state.updates.progress?.state = .calledOff
                }
                answer = state.updates
            default: throw Problem(.unknownAsk, A.name)
            }
            return answer as! A.Answer
        }
    }
}

func pretendJob(
    _ id: Int, _ name: String, _ state: JobReport.State, _ change: (inout JobReport) throws -> Void = { _ in }
) rethrows -> JobReport {
    var job = JobReport(
        job: JobID(id), name: name, state: state, submittedBy: "Claude Code",
        addedAt: Date(timeIntervalSinceNow: -7200), command: ["blender", "-b", "scene.blend", "-a"])
    job.log = "/Volumes/Work/bullpen.log"
    try change(&job)
    return job
}

/// A script that has its turn for the first time: no frames, no scene, no estimate and no measured memory.
func scriptTurn(_ state: JobReport.State, now: Date = Date()) -> JobReport {
    pretendJob(21, "Bake", state) {
        ($0.log, $0.command, $0.workload) = (nil, ["python3", "bake.py"], .gpu)
        $0.addedAt = now.addingTimeInterval(-300)
        if state == .rendering { $0.startedAt = now.addingTimeInterval(-240) }
    }
}

/// A queue with something in every place.
/// - Parameter isComplete: Whether every finished frame has a picture, and not only the last ones.
func busyQueue(frames folder: URL? = nil, isComplete: Bool = false, now: Date = Date()) throws
    -> PretendService
{
    func picture(_ name: String, _ hue: Double, at part: Double = 0.4) throws -> String? {
        guard let folder else { return nil }
        let file = folder.appending(path: "\(name).png")
        let path = file.path(percentEncoded: false)
        // The same name is always the same picture, and a large one takes a moment to draw.
        if !FileManager.default.fileExists(atPath: path) {
            try drawLandscape(hue: hue, at: part, width: isComplete ? 3840 : 960, to: file)
        }
        return path
    }
    func left(_ least: Double, _ most: Double, startsIn wait: Double = 0) -> TimeLeft {
        var left = TimeLeft(leastSeconds: least, mostSeconds: most, basedOn: .recentFrames)
        left.earliestFinish = now.addingTimeInterval(wait + least)
        left.latestFinish = now.addingTimeInterval(wait + most)
        return left
    }
    /// The same everywhere, because the screens show it in several places.
    func seconds(_ frame: Int) -> Double {
        frame == 84 ? 207 : (70 + 9 * sin(Double(frame) / 11 + 1.5) + Double(frame % 7)).rounded()
    }
    var state = PretendService.State()
    state.space = .init(
        jobs: [
            .init(
                job: JobID(12), name: "Opening shot", folder: "/Volumes/Renders/opening", frames: 96,
                bytes: 3_000_000_000),
            .init(
                job: JobID(11), name: "Opening test", folder: "/Volumes/Renders/test", frames: 8,
                bytes: 212_000_000, replacedBytes: 53_000_000, endedAt: now.addingTimeInterval(-9000)),
        ], freeBytes: 1_200_000_000_000, totalBytes: 2_000_000_000_000, framesThatFit: 36_700)
    state.frames = try (1...96).map { frame in
        var one = FramesAsk.Frame(
            frame: frame,
            // The sun moves on with every frame, and jumps in the one that is flagged for it.
            file: isComplete || frame > 82
                ? try picture(
                    "frame\(String(format: "%04d", frame))", 0.45 + Double(frame) / 480,
                    at: Double(frame == 91 ? 132 : frame) / 240) : nil,
            seconds: seconds(frame), at: now.addingTimeInterval(Double(frame - 96) * 70),
            bytes: 31_300_000, brightness: 0.58, change: 0.02)
        switch frame {
        case 71: one.isMarked = true
        case 84: one.flags = [.init(.slow, "3:27, adjacent frames 1:16")]
        case 91: (one.isMarked, one.flags) = (true, [.init(.jump)])
        case 93: one.tries = 2
        default: break
        }
        return one
    }
    let opening = try pretendJob(12, "Opening shot", .rendering) {
        ($0.framesDone, $0.framesTotal, $0.timeLeft) = (96, 240, left(9900, 10800))
        ($0.program, $0.engine, $0.width, $0.height) = ("Blender 5.2.3", "CYCLES", 3840, 2160)
        ($0.workload, $0.memoryNeeded, $0.folder) = (.gpu, 14 << 30, "/Volumes/Renders/opening")
        $0.latestFrame = .init(frame: 96, file: try picture("opening", 0.65), seconds: seconds(96), at: now)
    }
    let logo = pretendJob(13, "Logo, still", .waiting) {
        ($0.reason, $0.submittedBy) = ("Runs after the current frame of Opening shot", "Codex")
        ($0.framesDone, $0.framesTotal, $0.timeLeft) = (0, 1, left(40, 40, startsIn: 30))
        ($0.program, $0.workload, $0.memoryNeeded) = ("Blender 5.2.3", .gpu, 4 << 30)
    }
    let closing = try pretendJob(14, "Closing shot", .needsApproval) {
        ($0.reason, $0.needsAnswer) = ("The test frames are ready", true)
        ($0.framesDone, $0.framesTotal, $0.program) = (3, 240, "Blender 5.2.3")
        $0.folder = "/Volumes/Renders/closing"
        if folder != nil {
            $0.latestFrame = .init(
                frame: 240, file: try picture("closing-240", 0.6, at: 0.9), seconds: 98, at: now)
        }
        ($0.workload, $0.memoryNeeded, $0.timeLeft) = (.gpu, 22 << 30, left(21600, 25200, startsIn: 10800))
    }
    let title = pretendJob(15, "Title card", .waiting) {
        $0.reason = "Waiting for 18 GB of memory, 15 GB is available"
        ($0.framesDone, $0.framesTotal, $0.timeLeft) = (0, 60, left(1320, 1560, startsIn: 10800))
        ($0.submittedBy, $0.workload, $0.memoryNeeded, $0.program) = (
            "Codex", .gpu, 18 << 30, "Blender 5.2.3"
        )
    }
    let test = try pretendJob(11, "Opening test", .finished) {
        ($0.framesDone, $0.framesTotal, $0.secondsPerFrame) = (8, 8, 58)
        ($0.program, $0.engine, $0.width, $0.height) = ("Blender 5.2.3", "CYCLES", 1920, 1080)
        $0.endedAt = now.addingTimeInterval(-9000)
        $0.latestFrame = .init(frame: 8, file: try picture("test", 0.8), seconds: 58, at: now)
    }
    let export = pretendJob(10, "Export", .failed) {
        ($0.reason, $0.command) = ("The script ended with code 1", ["ffmpeg"])
        ($0.submittedBy, $0.endedAt) = ("Script", now.addingTimeInterval(-90000))
    }
    var request = ChangeRequest(
        id: 3, state: .open, kind: .move, job: title.job, name: title.name, placement: .first,
        ahead: opening.job,
        aheadName: opening.name, requestedBy: "Codex",
        why: "The client is waiting for this card. It is short, and the shot can wait.",
        at: now.addingTimeInterval(-240))
    func finish(_ least: Double, _ most: Double) -> ChangeRequest.Effect.Finish {
        .init(earliest: now.addingTimeInterval(least), latest: now.addingTimeInterval(most))
    }
    request.effect = .init(
        pauses: opening.job,
        changes: [
            .init(
                job: title.job, name: title.name, finishNow: finish(12100, 13300),
                finishThen: finish(1400, 1700)),
            .init(
                job: opening.job, name: opening.name, finishNow: finish(9900, 10800),
                finishThen: finish(11300, 12500)),
        ])
    state.status = .init(rendering: [opening], line: [logo, closing, title], ended: [test, export])

    var details = JobReport.Details()
    let times = (1...96).map { frame in
        JobReport.Details.FrameTime(frame: frame, seconds: seconds(frame))
    }
    let sorted = times.sorted { $0.seconds < $1.seconds }
    func average(_ some: ArraySlice<JobReport.Details.FrameTime>) -> Double {
        some.map(\.seconds).reduce(0, +) / Double(some.count)
    }
    details.current = .init(frame: 97, began: now.addingTimeInterval(-30), sample: 40, samples: 128)
    (details.frames, details.frameTimes) = (FrameSet(1...240), times)
    details.timing = .init(
        averageSeconds: average(times[...]), recentSeconds: average(times.suffix(10)), fastest: sorted[0],
        slowest: sorted[95])
    details.framesRerendered = FrameSet([93])
    var scene = JobReport.Details.Scene()
    (scene.program, scene.engine, scene.width, scene.height) = ("Blender 5.2.3", "CYCLES", 3840, 2160)
    (scene.samples, scene.noiseThreshold, scene.denoiser) = (128, 0.02, "OpenImageDenoise")
    (scene.device, scene.shutter, scene.color) = ("GPU", 0.5, "AgX, High Contrast")
    (scene.format, scene.bitDepth, scene.fps) = ("PNG", 16, 24)
    details.scene = scene
    state.status.requests = [request]
    var tests = JobReport.Details()
    (tests.frames, tests.testFrames) = (FrameSet(1...240), FrameSet([1, 120, 240]))
    tests.testResults = try zip([1, 120, 240], [91.0, 106, 98]).map { frame, seconds in
        .init(
            frame: frame,
            file: try picture("closing-\(frame)", 0.3 + Double(frame) / 800, at: 0.3 + Double(frame) / 400),
            seconds: seconds,
            at: now)
    }
    tests.timing = .init(
        averageSeconds: 98, recentSeconds: nil, fastest: .init(frame: 1, seconds: 91),
        slowest: .init(frame: 120, seconds: 106))
    tests.scene = scene
    state.details = [opening.job: details, closing.job: tests]

    state.mac.model = "Mac Studio"
    (state.mac.chip, state.mac.cpuCores, state.mac.gpuCores) = ("M4 Max", 16, 40)
    (state.mac.gpuPercent, state.mac.cpuPercent, state.mac.memoryUsedBytes) = (98, 12, 41 << 30)
    (state.mac.gpuWatts, state.mac.cpuWatts, state.mac.systemWatts) = (64, 9, 96)
    (state.mac.gpuTemperature, state.mac.cpuTemperature) = (71, 58)
    state.mac.fans = [.init(name: "Left", rpm: 1840), .init(name: "Right", rpm: 1835)]
    (state.mac.diskFreeBytes, state.mac.diskTotalBytes) = (1_200_000_000_000, 2_000_000_000_000)
    state.mac.history = (0..<60).map { step in
        var sample = MacReport.Sample(at: now.addingTimeInterval(Double(step - 60) * 5))
        sample.gpuPercent = step == 22 ? 71 : 97 + sin(Double(step))
        sample.cpuPercent = 14 + 9 * sin(Double(step) / 8)
        sample.memoryUsedBytes = Int64((40 + 1.5 * sin(Double(step) / 5)) * Double(1 << 30))
        sample.systemWatts = 95 + 3 * sin(Double(step) / 3)
        return sample
    }
    state.mac.rendering = [.init(name: "Opening shot", job: opening.job), .init(name: "Blender")]
    state.mac.programs = [
        .init(
            name: "Opening shot", app: "/Applications/Blender.app", job: opening.job, processes: 1,
            cpuPercent: 108, memoryBytes: 14 << 30),
        .init(name: "python3", processes: 6, cpuPercent: 212, memoryBytes: 600 << 20),
        .init(
            name: "Safari", app: "/Applications/Safari.app", processes: 9, cpuPercent: 7, memoryBytes: 3 << 30
        ),
    ]
    state.issues.issues = [
        .init(
            at: now.addingTimeInterval(-300), kind: "retry", text: "Blender crashed. Retry 1 of 3",
            job: opening.job, name: "Opening shot"),
        .init(
            at: now.addingTimeInterval(-90000), kind: "failed", text: "Failed. The script ended with code 1",
            job: export.job, name: "Export"),
        .init(
            at: now.addingTimeInterval(-190_000), kind: "gpu_reset", text: "The GPU was reset"),
    ]
    return PretendService(state)
}

/// Beside a render, a script that has made the same image twelve times, and others with an upright image and without one.
///
/// Every test saved over the file of the one before. So only the newest one has its original, and the others a small copy.
func testQueue(images folder: URL, now: Date = Date()) throws -> PretendService {
    func image(
        _ job: Int, _ name: String, _ size: (Int, Int), at: Date, isReplaced: Bool = false,
        draw: (URL, Int) throws -> Void
    ) throws -> JobImage {
        let (file, copy) = (folder.appending(path: name), folder.appending(path: "job-\(job).png"))
        if !isReplaced { try draw(file, size.0) }
        try draw(copy, size.0 / 2)
        let facts = JobImage.look(at: file.path(percentEncoded: false)) ?? (0, .distantPast)
        return JobImage(
            file: file.path(percentEncoded: false), copyFile: copy.path(percentEncoded: false), width: size.0,
            height: size.1, at: at, bytes: isReplaced ? 1 : facts.bytes, modifiedAt: facts.modifiedAt)
    }
    func script(_ id: Int, _ name: String, minutesAgo: Double, took: Double) -> JobReport {
        pretendJob(id, name, .finished) {
            ($0.log, $0.command, $0.workload) = (nil, ["python3", "still.py"], .gpu)
            $0.memoryNeeded = 9 << 30
            $0.endedAt = now.addingTimeInterval(-60 * minutesAgo)
            ($0.startedAt, $0.took) = ($0.endedAt!.addingTimeInterval(-took), took)
            $0.addedAt = $0.startedAt!
        }
    }
    let notes = [
        38: "Give the ball a color.", 39: "Too cold. Try late afternoon light.",
        40: "Better. The floor is too dark now, and the shadow of the vase runs into the edge of the table.",
        41: "Light is right. Try the ball in teal.",
    ]
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let service = try busyQueue(frames: folder, now: now)
    try service.state.withLock { state in
        var tests = try (31...42).reversed().map { number in
            let isUpright = number == 36
            var test = script(
                number, "Still life", minutesAgo: 8 + Double(42 - number) * 6, took: Double(17 + number % 4))
            test.note = notes[number]
            test.image = try image(
                number, "look.png", isUpright ? (1080, 1920) : (1920, 1080), at: test.endedAt!,
                isReplaced: number < 42
            ) { file, width in
                try drawStillLife(
                    warm: min(1, max(0, Double(number - 37) / 4)), isTeal: number == 42,
                    size: isUpright ? (width, width * 16 / 9) : (width, width * 9 / 16), to: file)
            }
            return test
        }
        var poster = script(28, "Poster", minutesAgo: 95, took: 24)
        poster.image = try image(28, "poster.png", (1080, 1920), at: poster.endedAt!) { file, width in
            try drawStillLife(warm: 1, isTeal: false, size: (width, width * 16 / 9), to: file)
        }
        let cleanup = script(27, "cleanup.sh", minutesAgo: 110, took: 4)
        tests += [poster, cleanup]
        state.status.line = []
        state.status.requests = nil
        (state.status.ended, state.older) = (
            Array(tests.prefix(4)) + [poster, cleanup], Array(tests[4..<12])
        )
        for test in tests { state.details[test.job] = .init() }
    }
    return service
}

/// A ball and a vase in front of a wall with light on it.
/// - Parameter warm: From 0 for a cold light to 1 for a warm one.
func drawStillLife(warm: Double, isTeal: Bool, size: (width: Int, height: Int), to file: URL) throws {
    let context = CGContext(
        data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let (width, height) = (Double(size.width), Double(size.height))
    // As large as the shorter side allows, in the middle.
    let unit = min(width / 320, height / 180)
    func mixed(_ cold: (Double, Double, Double), _ hot: (Double, Double, Double)) -> CGColor {
        CGColor(
            srgbRed: cold.0 + (hot.0 - cold.0) * warm, green: cold.1 + (hot.1 - cold.1) * warm,
            blue: cold.2 + (hot.2 - cold.2) * warm, alpha: 1)
    }
    func ellipse(_ x: Double, _ y: Double, _ across: Double, _ up: Double, _ color: CGColor) {
        context.setFillColor(color)
        context.fillEllipse(
            in: CGRect(
                x: width / 2 + (x - 160 - across) * unit, y: height * 0.3 + (y - 54 - up) * unit,
                width: 2 * across * unit, height: 2 * up * unit))
    }
    let light = mixed((0.56, 0.64, 0.85), (0.96, 0.81, 0.56))
    context.setFillColor(mixed((0.2, 0.22, 0.31), (0.3, 0.27, 0.25)))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ellipse(86, 118, 92, 66, light.copy(alpha: 0.5)!)
    ellipse(86, 118, 52, 38, light.copy(alpha: 0.6)!)
    context.setFillColor(mixed((0.31, 0.26, 0.23), (0.42, 0.33, 0.26)))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height * 0.3))
    ellipse(214, 36, 62, 9, CGColor(gray: 0, alpha: 0.28))
    ellipse(
        196, 70, 36, 36,
        isTeal
            ? CGColor(srgbRed: 0.18, green: 0.43, blue: 0.45, alpha: 1)
            : CGColor(srgbRed: 0.71, green: 0.33, blue: 0.24, alpha: 1))
    ellipse(184, 83, 13, 13, light.copy(alpha: 0.5)!)
    ellipse(257, 62, 11, 28, CGColor(srgbRed: 0.91, green: 0.89, blue: 0.85, alpha: 1))
    ellipse(257, 94, 6, 16, CGColor(srgbRed: 0.91, green: 0.89, blue: 0.85, alpha: 1))
    let target = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(target, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
}

/// Hills in front of a sky, so that a frame looks like one.
/// - Parameter part: How far the sun is on its way, from 0 to 1.
func drawLandscape(hue: Double, at part: Double, width pixels: Int = 960, to file: URL) throws {
    let (width, height) = (960, 540)
    let scale = pixels / width
    let context = CGContext(
        data: nil, width: pixels, height: height * scale, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.scaleBy(x: Double(scale), y: Double(scale))
    for row in 0..<height {
        let up = Double(row) / Double(height)
        context.setFillColor(
            red: 0.35 + 0.55 * (1 - up), green: 0.35 + 0.3 * (1 - up), blue: hue, alpha: 1)
        context.fill(CGRect(x: 0, y: row, width: width, height: 1))
    }
    context.setFillColor(red: 1, green: 0.93, blue: 0.78, alpha: 1)
    context.fillEllipse(in: CGRect(x: 90 + 710 * part, y: 190 + 240 * sin(.pi * part), width: 70, height: 70))
    for (layer, shade) in [0.42, 0.28, 0.14].enumerated() {
        context.setFillColor(red: shade * 0.8, green: shade, blue: shade * 1.2, alpha: 1)
        context.move(to: .zero)
        for x in stride(from: 0, through: width, by: 8) {
            let hill = sin(Double(x) / (90 - 20 * Double(layer)) + Double(layer) * 2)
            context.addLine(to: CGPoint(x: Double(x), y: 230 - 70 * Double(layer) + 34 * hill))
        }
        context.addLine(to: CGPoint(x: width, y: 0))
        context.fillPath()
    }
    let target = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(target, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
}
