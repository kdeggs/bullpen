import BullpenCore
import BullpenProtocol
import SwiftUI

/// The queue on the left, the job somebody looks at in the middle, and its numbers on the right.
struct LiveScreen: View {
    let queue: Queue
    let headings: Headings
    @Environment(\.palette) private var palette

    var body: some View {
        // Search results stand in a column of this screen.
        if queue.tests.isFull, !queue.isSearching, let job = queue.shown, job.job == queue.tests.job {
            FullWindow(job: job, queue: queue)
        } else {
            columns
        }
    }

    private var columns: some View {
        HStack(spacing: 0) {
            Group {
                if queue.isSearching {
                    FoundList(queue: queue)
                } else {
                    QueueList(queue: queue, headings: headings)
                }
            }
            .frame(width: 290)
            palette.line.frame(width: 1)
            if let job = queue.shown {
                if job.state == .needsApproval {
                    ReviewScreen(job: job, queue: queue).id(job.job)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Nothing goes over from one job to the next: no number that turns, and no form that somebody has open.
                    JobScreen(job: job, queue: queue).id(job.job)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                palette.line.frame(width: 1)
                Group {
                    if let request = queue.request {
                        RequestPanel(request: request, queue: queue)
                    } else if job.state == .needsApproval {
                        ReviewPanel(job: job, queue: queue).id(job.job)
                    } else {
                        // Beside another test, they are those of that one.
                        let job = queue.tests.current(for: job)
                        JobNumbers(job: job, queue: queue).id(job.job)
                    }
                }
                .frame(width: 270)
            } else if queue.current != nil {
                // The answer about it is on its way.
                AfterAMoment { LiveLoading(hasQueue: false) }
            } else {
                NoRenders(queue: queue).frame(maxWidth: .infinity, maxHeight: .infinity)
                palette.line.frame(width: 1)
                Group {
                    if let request = queue.request {
                        RequestPanel(request: request, queue: queue)
                    } else if let mac = queue.mac {
                        MacColumn(mac: mac)
                    }
                }
                .frame(width: 270)
            }
        }
    }
}

struct JobScreen: View {
    let job: JobReport
    let queue: Queue
    @AppStorage("overlay") private var overlay = Overlay.basic
    @AppStorage("grid") private var hasGrid = false
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                head
                if let problem = queue.problem { Notice(text: problem) { queue.problem = nil } }
                if let changed = Wording.filesChanged(current) {
                    Notice(title: changed.title, text: changed.text)
                }
                ForEach(notes, id: \.self) { Notice(text: $0) }
                if let older = queue.pickedOlderFrame {
                    HStack {
                        Text("Frame \(older.frame)").font(.strong)
                        Spacer()
                        Button("Show the newest frame") { queue.showNewestFrame() }.buttonStyle(
                            PlainButton())
                    }
                }
                if hasStage {
                    TestStage(job: current, queue: queue).aspectRatio(16.0 / 9, contentMode: .fit)
                } else {
                    FrameView(
                        job: current, chosen: queue.pickedOlderFrame, overlay: overlay, hasGrid: hasGrid,
                        zoomer: hasStageButtons ? queue.tests.zoomer : nil,
                        instead: queue.tests.instead(of: current.job))
                    if current.latestFrame?.file != nil { overlays }
                }
                if queue.tests.all.count > 1 { TestRow(name: job.name, tests: queue.tests) }
                if job.framesTotal != nil, current.job == job.job {
                    TimingView(job: job, timing: timing, picked: queue.pickedOlderFrame?.frame) { frame in
                        Task { await queue.show(frame: frame, of: job.job) }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .background(palette.stage)
    }

    /// This job, or another test that somebody has chosen below its image.
    private var current: JobReport { queue.tests.current(for: job) }
    /// Whether there is an image, or a comparison, in the place of the newest frame.
    private var hasStage: Bool {
        queue.pickedOlderFrame == nil
            && (queue.tests.compared != nil || current.shownImage != nil || current.hasOnlyImages)
    }

    private var hasStageButtons: Bool {
        queue.pickedOlderFrame == nil && (hasStage || TestSeries.canHave(current))
            && TestThumbnail.key(of: current) != nil
    }

    private var timing: Timing {
        Timing(
            frames: job.details?.frames, times: queue.frameTimes, rendering: job.details?.current?.frame,
            done: job.framesDone)
    }

    /// What somebody should know about this job, apart from its state.
    private var notes: [String] {
        let job = current
        var notes = [job.timeLeft?.slowdown].compactMap(\.self) + (job.details?.warnings ?? [])
        if let older = job.details?.scene?.olderFrames {
            notes.append("The scene has changed since these frames were rendered: \(older)")
        }
        if let reset = job.details?.framesDuringReset {
            notes.append("The GPU was reset while these frames were rendering: \(reset)")
        }
        if let question = Wording.filesInTheWay(job) ?? Wording.framesWaiting(job) {
            notes.insert(question, at: 0)
        }
        if queue.hidesNoteBox, let note = job.note { notes.append("Note: \(note)") }
        return notes
    }

    /// About the test on screen, because its buttons are beside its image.
    private var head: some View {
        let job = current
        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 9) {
                    AppIcon(path: AppIcon.path(of: job.program), size: 22)
                    Text(job.name).font(.title).lineLimit(1).accessibilityAddTraits(.isHeader)
                    if let words = Wording.rerenders(job) { Chip(text: words) }
                }
                HStack(spacing: 6) {
                    Text("\(Self.state(of: job)), submitted by")
                    AppIcon(path: AppIcon.path(of: job.submittedBy), size: 14)
                    Text(job.submittedBy)
                }
                .foregroundStyle(palette.quietOnStage)
                .lineLimit(1)
                .accessibilityElement(children: .combine)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                Button("Log") { queue.logOf = Queue.OpenLog(job: job) }.buttonStyle(PlainButton())
                if hasStageButtons { StageButtons(tests: queue.tests) }
                buttons(for: job)
                if job.hasEnded, !Reading.isTurn(job) {
                    Button("Submit again…") { Task { await queue.submitAgain(job.job) } }
                        .buttonStyle(PlainButton())
                }
            }
            .layoutPriority(1)
        }
    }

    static func state(of job: JobReport) -> String {
        guard job.hasEnded else { return Wording.activity(job) }
        let words = Reading.state(job)
        let ended = words.prefix(1).uppercased() + words.dropFirst()
        if job.state == .failed, let reason = job.reason { return "\(ended). \(reason)" }
        return job.endedAt.map { "\(ended) \(Reading.day($0))" } ?? ended
    }

    private func buttons(for job: JobReport) -> some View {
        ForEach(Self.actions(for: job), id: \.title) { title, action in
            Button(title) {
                Task {
                    if action == .cancel {
                        await queue.cancel(job)
                    } else {
                        await queue.control(job.job, action)
                    }
                }
            }
            .buttonStyle(PlainButton(isOn: action == .approve))
        }
    }

    private static func replacing(_ job: JobReport) -> [(title: String, action: ControlAsk.Action)] {
        job.framesInTheWay == nil ? [] : [("Replace and resume", .resumeReplacing)]
    }
    /// What somebody can do with a job in each state. The menu of the job has more.
    static func actions(for job: JobReport) -> [(title: String, action: ControlAsk.Action)] {
        switch job.state {
        // The rest of the choices stand beside the test frames.
        case .needsApproval: [("Approve test frames", .approve)]
        // Only its own terminal can start a script again.
        case .failed, .cancelled: Reading.isTurn(job) ? [] : replacing(job) + [("Resume", .resume)]
        case .finished: []
        case .paused, .held: replacing(job) + [("Resume", .resume), ("Cancel job", .cancel)]
        // A command in one piece has no frame to stop after.
        case .rendering where job.framesTotal == nil: [("Cancel job", .cancel)]
        case .rendering where job.reason == nil:
            [("Pause", .pause), ("Stop after this frame", .stopAfterFrame)]
        case .rendering: [("Keep rendering", .resume)]
        default: [("Pause", .pause), ("Cancel job", .cancel)]
        }
    }

    private var overlays: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text("Frame overlay").foregroundStyle(palette.quietOnStage).padding(.trailing, 4)
                ForEach(Overlay.allCases, id: \.self) { one in
                    Button(one.title) { overlay = one }
                        .buttonStyle(PlainButton(isOn: overlay == one))
                        .accessibilityAddTraits(overlay == one ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Frame overlay")
            Button("Composition grid") { hasGrid.toggle() }
                .buttonStyle(PlainButton(isOn: hasGrid))
                .accessibilityAddTraits(hasGrid ? .isSelected : [])
            Spacer()
        }
    }
}

/// Something somebody should read, in a sentence or two.
struct Notice: View {
    var title: String?
    let text: String
    var close: (() -> Void)?
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Light(kind: .look)
            VStack(alignment: .leading, spacing: 1) {
                if let title { Text(title).font(.strong).foregroundStyle(palette.amber) }
                Text(text).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let close { Button("Dismiss", action: close).buttonStyle(PlainButton()) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(palette.box, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.line) }
    }
}

/// The right column: time left, frame times, and how the job renders.
struct JobNumbers: View {
    let job: JobReport
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let left = job.timeLeft { timeLeft(left) }
                frames
                if job.details == nil { AfterAMoment { SkeletonRows(count: 5) } }
                if let scene = job.details?.scene, scene.engine != nil || scene.program != nil {
                    settings(scene)
                }
                if let image = job.image { ImageFacts(image: image, file: queue.tests.file(of: job)) }
                output
                if Self.takesChanges(job, writingAbout: queue.writingAbout) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Not what you wanted?").font(.strong).accessibilityAddTraits(.isHeader)
                        Text(
                            "Tell \(job.submittedBy) what should change. This ends the job, but its finished frames are kept."
                        ).foregroundStyle(palette.quiet)
                        RequestChanges(job: job, queue: queue)
                    }
                    .padding(.top, 18)
                }
                NoteBox(job: job, queue: queue)
            }
            // Rows fill the column, but a job can be without any, and then its background has to.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 14)
        }
        .background(palette.panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Job progress and render settings")
    }

    /// An agent can do something with it, and there is something to look at.
    /// Whoever has the box open keeps it, also when the job ends.
    static func takesChanges(_ job: JobReport, writingAbout: JobID? = nil) -> Bool {
        writingAbout == job.job || Reading.isFromAgent(job) && !job.hasEnded && (job.framesDone ?? 0) > 0
    }

    private func timeLeft(_ left: TimeLeft) -> some View {
        let middle = (left.leastSeconds + left.mostSeconds) / 2
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(Array(Self.flaps(middle).enumerated()), id: \.offset) { _, flap in
                    Flap(
                        text: flap.number, size: 50, height: 64, width: flap.number.count > 1 ? 78 : 52,
                        turns: true)
                    Text(flap.unit).foregroundStyle(palette.quiet).padding(.bottom, 4)
                }
                Text("left").foregroundStyle(palette.quiet).padding(.bottom, 4)
            }
            Text("Estimated \(Reading.timeLeft(left)), \(Reading.basis(left.basedOn))")
                .foregroundStyle(palette.quiet)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 12)
        .spoken("Time left, estimated \(Reading.timeLeft(left)), \(Reading.basis(left.basedOn))")
    }

    /// The middle of the range, in the units `Words.length` uses.
    static func flaps(_ seconds: Double) -> [(number: String, unit: String)] {
        let parts = Words.length(seconds).split(separator: " ").map(String.init)
        guard parts.first != "under" else { return [("1", "s")] }
        return stride(from: 0, to: parts.count - 1, by: 2).map { (parts[$0], parts[$0 + 1]) }
    }

    @ViewBuilder private var frames: some View {
        let timing = job.details?.timing
        // Such a job has no progress to show. The time is as of the last look, which redraws it.
        if job.framesTotal == nil {
            if let since = Wording.since(job, now: queue.lookedAt) {
                Row(since.name, since.time, isStrong: true)
            }
            Row("Added", Reading.day(job.addedAt, now: queue.lookedAt))
        }
        Row("Frames rendered", job.framesTotal.map { "\(job.framesDone ?? 0) of \($0)" }, isStrong: true)
        Row("Estimated finish", job.timeLeft.flatMap { Wording.finish($0) }, isStrong: true)
        Row("Average", timing.map { "\(Words.clock($0.averageSeconds)) per frame" })
        Row("Last 10 frames", timing?.recentSeconds.map { "\(Words.clock($0)) per frame" })
        if let timing, timing.fastest != timing.slowest {
            Row("Fastest", "\(Words.clock(timing.fastest.seconds)), frame \(timing.fastest.frame)")
            Row(
                "Slowest", "\(Words.clock(timing.slowest.seconds)), frame \(timing.slowest.frame)",
                isPointedOut: timing.slowest.seconds > 1.5 * timing.averageSeconds)
        }
        Row("Memory", job.memoryNeeded.map { Words.memory($0) })
    }

    @ViewBuilder private func settings(_ scene: JobReport.Details.Scene) -> some View {
        heading("Render settings")
        Row(
            "Engine",
            [scene.engine.map(Reading.engine), scene.program].compactMap(\.self).joined(separator: ", "))
        Row("Device", scene.device)
        Row(
            "Samples",
            scene.samples.map { samples in
                "\(samples)"
                    + (scene.noiseThreshold.map { ", noise threshold \(Wording.threshold($0))" } ?? "")
            })
        Row("Denoiser", scene.denoiser)
        Row("Motion blur", scene.shutter.map(Wording.shutter))
        Row("Color", scene.color)
    }

    @ViewBuilder private var output: some View {
        let scene = job.details?.scene
        if job.folder != nil || scene?.format != nil {
            heading("Output")
            Row(
                "Format",
                scene?.format.map { format in
                    [
                        Reading.format(format), scene?.bitDepth.map { "\($0)-bit" },
                        Wording.size(scene?.width, scene?.height),
                    ].compactMap(\.self).joined(separator: ", ")
                })
            Row("Folder", job.folder.map(Wording.path))
            Row("Size", Wording.size(of: job.details))
            Row("GPU energy", job.details?.gpuWattHours.map { "about \(Reading.energy($0))" })
            Row("When it ends", job.details?.afterwards.map(CommandLineText.quoted))
            Row(
                "Copies",
                job.details?.copies.map {
                    "\($0.frames) checked" + ($0.framesLeft > 0 ? ", \($0.framesLeft) to come" : "")
                })
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.strong).padding(.top, 16).padding(.bottom, 6).accessibilityAddTraits(.isHeader)
    }
}

/// What to do when the queue is empty.
struct NoRenders: View {
    let queue: Queue
    static let command = "bullpen add -- blender -b scene.blend -a"
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("No renders yet").font(.text(24, .semibold)).accessibilityAddTraits(.isHeader)
            Text("Click New render to add your first job, or add one from Terminal.")
                .foregroundStyle(palette.quiet)
            Seam(part: nil)
            Button("New render") { queue.screen = .new }.buttonStyle(PlainButton(isOn: true))
            CommandBox(command: Self.command)
            OptionalSetup(queue: queue).padding(.top, 10)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { Stripes() }
    }
}

/// A command to run in Terminal.
struct CommandBox: View {
    let command: String
    @State private var isCopied = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack {
            Text(command).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
            Spacer()
            Button(isCopied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                isCopied = true
            }
            .buttonStyle(PlainButton())
        }
        .padding(12)
        .background(palette.box, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.line) }
        .frame(maxWidth: 560)
        .task(id: isCopied) {
            guard isCopied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            isCopied = false
        }
    }
}
