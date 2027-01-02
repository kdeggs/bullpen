import BullpenCore
import BullpenProtocol
import SwiftUI

/// On top of the queue: what waits for the owner of the Mac.
struct NeedsYou: View {
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        let count = queue.requests.count + queue.approvals.count
        HStack {
            Text("Needs you").font(.strong).accessibilityAddTraits(.isHeader)
            Spacer()
            Text("\(count)").foregroundStyle(palette.quiet)
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
        ForEach(queue.requests) { row($0) }
        ForEach(queue.approvals, id: \.job) { JobRow(job: $0, queue: queue) }
        palette.line.frame(height: 1).padding(.top, 10)
    }

    private func row(_ request: ChangeRequest) -> some View {
        let isShown = queue.pickedRequest == request.id
        return Button {
            queue.pick(request)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Light(kind: .look).padding(.top, 4)
                VStack(alignment: .leading, spacing: 1) {
                    Text(Reading.question(request)).font(.strong).multilineTextAlignment(.leading)
                    Text(Wording.asker(request)).font(.small).foregroundStyle(palette.quiet)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isShown ? palette.selected : .clear)
            .contentShape(.rect)
        }
        .buttonStyle(BareButton(radius: 0, outset: 0))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isShown ? .isSelected : [])
    }
}

/// A request with its reason, what would happen, and one button for each answer.
struct RequestPanel: View {
    let request: ChangeRequest
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    AppIcon(path: AppIcon.path(of: request.requestedBy), size: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Reading.question(request)).font(.text(15, .semibold))
                            .accessibilityAddTraits(.isHeader)
                        Text("\(Wording.asker(request)), \(Reading.day(request.at))")
                            .foregroundStyle(palette.quiet)
                    }
                }
                if let why = request.why {
                    HStack(spacing: 11) {
                        palette.red.frame(width: 2)
                        Text("“\(why)”").textSelection(.enabled)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 12)
                }
                let steps = Consequences(request, in: queue.status).steps
                if !steps.isEmpty {
                    Text(request.kind == .update ? "If you install it" : "If you allow it").font(.strong)
                        .padding(.top, 8).padding(.bottom, 8)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        palette.line.frame(height: 1)
                        HStack(alignment: .top, spacing: 11) {
                            Flap(text: "\(index + 1)", size: 22, height: 30, width: 24).accessibilityHidden(
                                true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(step.title).font(.strong)
                                if let detail = step.detail {
                                    Text(detail).font(.small).foregroundStyle(palette.quiet)
                                }
                            }
                        }
                        .padding(.vertical, 9)
                        .accessibilityElement(children: .combine)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Button(Wording.allows(request)) { answer(true) }.buttonStyle(PlainButton(isOn: true))
                    Button(Wording.declines(request)) { answer(false) }.buttonStyle(PlainButton())
                }
                .padding(.top, 12)
                Text("Applies to this request only.").font(.small).foregroundStyle(palette.quiet)
                    .padding(.top, 8)
            }
            .fixedSize(horizontal: false, vertical: true)
            // Without steps nothing in here is sure to fill the column.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 14)
        }
        .background(palette.panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Request")
    }

    private func answer(_ allows: Bool) {
        Task { await queue.answer(request.id, allows: allows) }
    }
}

/// What happens one after the other if a request is allowed. Only what the service has worked out.
struct Consequences {
    struct Step: Equatable {
        var title: String
        var detail: String?
    }
    private(set) var steps: [Step] = []

    init(_ request: ChangeRequest, in status: StatusAsk.Answer?, now: Date = Date()) {
        let jobs = (status?.rendering ?? []) + (status?.line ?? [])
        func job(_ id: JobID) -> JobReport? { jobs.first { $0.job == id } }
        func kept(_ job: JobReport?) -> String? {
            guard let done = job?.framesDone, done > 0 else { return nil }
            return done == 1 ? "Its finished frame is kept." : "All \(done) finished frames are kept."
        }
        func finish(_ time: ChangeRequest.Effect.Finish?) -> String? {
            guard let time else { return nil }
            var left = TimeLeft(leastSeconds: 0, mostSeconds: 0, basedOn: .recentFrames)
            (left.earliestFinish, left.latestFinish) = (time.earliest, time.latest)
            return Wording.finish(left, now: now)
        }
        switch request.kind.action {
        case .cancel:
            steps = [.init(title: "\(request.name) ends right away", detail: kept(job(request.job)))]
        case .pause, .stopAfterFrame:
            let (one, isPause) = (job(request.job), request.kind.action == .pause)
            let title =
                one?.state == .rendering || one?.isAtWork == true
                ? "\(isPause ? "pauses" : "ends") after its frame"
                : isPause ? "stays paused until someone resumes it" : "ends right away"
            steps = [.init(title: "\(request.name) \(title)", detail: kept(one))]
        case .resume, .resumeReplacing, .approve, nil: break
        }
        if request.kind == .update, let version = request.version {
            // Commands in one piece run to their end, and scripts don't notice.
            let pausing = (status?.rendering ?? []).filter(Reading.hasFramesLeft)
            steps = pausing.map {
                .init(title: "\($0.name) pauses after the current frame", detail: kept($0))
            }
            steps.append(
                .init(
                    title: "Bullpen starts version \(version)",
                    detail:
                        "If it doesn't start, Bullpen goes back to version \(Bullpen.version) with the same queue."
                )
            )
            steps += pausing.map {
                .init(
                    title: "\($0.name) resumes",
                    detail: "It has to load the scene again before it can continue.")
            }
        }
        guard let effect = request.effect else { return }
        let paused = effect.pauses.flatMap(job)
        if let paused {
            steps.append(.init(title: "\(paused.name) pauses after the current frame", detail: kept(paused)))
        }
        for change in effect.changes {
            guard let then = finish(change.finishThen) else { continue }
            let before = finish(change.finishNow).map { $0 == then ? "" : ", instead of \($0)" } ?? ""
            let isLater = change.finishNow.map { $0.latest < change.finishThen!.latest } ?? false
            let verb =
                change.job == paused?.job
                ? "resumes afterwards"
                : change.job == request.job ? "renders" : isLater ? "finishes later" : "finishes earlier"
            steps.append(.init(title: "\(change.name) \(verb)", detail: "Estimated finish \(then)\(before)"))
        }
    }
}

/// The test frames of a job, one large and all of them small, with what Bullpen has checked.
struct ReviewScreen: View {
    let job: JobReport
    let queue: Queue
    @AppStorage("overlay") private var overlay = Overlay.basic
    @Environment(\.palette) private var palette

    private var frames: [JobReport.LatestFrame] { job.details?.testResults ?? [] }
    private var shown: JobReport.LatestFrame? {
        frames.first { $0.frame == queue.pickedFrame } ?? frames.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 9) {
                        AppIcon(path: AppIcon.path(of: job.program), size: 22)
                        Text("\(job.name), \(Self.count(job))")
                            .font(.title)
                            .lineLimit(1).accessibilityAddTraits(.isHeader)
                    }
                    let rest = Reading.framesLeft(job)
                    HStack(spacing: 6) {
                        Text("Submitted by")
                        AppIcon(path: AppIcon.path(of: job.submittedBy), size: 14)
                        Text(
                            "\(job.submittedBy). \(Words.count(rest, "frame")) \(rest == 1 ? "waits" : "wait") for your approval."
                        )
                    }
                    .foregroundStyle(palette.quietOnStage)
                    .accessibilityElement(children: .combine)
                }
                if let problem = queue.problem { Notice(text: problem) { queue.problem = nil } }
                if let changed = Wording.filesChanged(job) {
                    Notice(title: changed.title, text: changed.text)
                }
                ForEach(Self.notices(job, isChanged: isChanged, hasNote: queue.hidesNoteBox), id: \.self) {
                    Notice(text: $0)
                }
                FrameView(job: job, chosen: shown, overlay: overlay, hasGrid: false)
                if frames.count > 1 { strip }
                if let done = job.framesDone, done > frames.count, !frames.isEmpty {
                    Text(
                        "These are the first \(frames.count) of \(done) test frames. You'll find the others in the output folder."
                    )
                    .foregroundStyle(palette.quietOnStage)
                }
                if let shown { checks(shown) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .background(palette.stage)
    }

    /// What to know before the rest renders.
    static func notices(_ job: JobReport, isChanged: Bool, hasNote: Bool = false) -> [String] {
        [hasNote ? job.note.map { "Note: \($0)" } : nil, failed(job), isChanged ? changed(job) : nil]
            .compactMap(\.self)
            + (job.details?.warnings ?? [])
    }
    private var isChanged: Bool { queue.hasSceneChanged(job) }
    static func changed(_ job: JobReport, now: Date = Date()) -> String {
        let what =
            job.details?.scene?.changedAt.map {
                "The scene was saved again \(Reading.day($0, now: now)), after these test frames were rendered"
            } ?? "The scene, or a file it uses, has changed since these test frames were rendered"
        return "\(what). If you approve them, the rest will render from the new version."
    }

    static func count(_ job: JobReport) -> String {
        let done = job.framesDone ?? job.details?.testResults?.count ?? 0
        guard let failed = Reading.failedTests(job) else { return Words.count(done, "test frame") }
        return "\(done) of \(Words.count(done + failed.count, "test frame"))"
    }
    /// Nobody may think that they have seen all of them.
    static func failed(_ job: JobReport) -> String? {
        Reading.failedTests(job).map {
            "Test \($0.count == 1 ? "frame" : "frames") \($0) failed, and approving the job won't render \($0.count == 1 ? "it" : "them") again. You can find the reason in the log."
        }
    }

    private var strip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(frames, id: \.frame) { frame in
                    let isShown = frame.frame == shown?.frame
                    Button {
                        queue.pickedFrame = frame.frame
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            SmallFrame(frame: frame, look: job.look).frame(width: 208, height: 117).clipped()
                                .overlay { if isShown { Rectangle().stroke(palette.text, lineWidth: 2) } }
                            HStack {
                                Text("Frame \(frame.frame)").font(.strong)
                                Spacer()
                                Text(frame.seconds.map { Words.clock($0) } ?? "")
                            }
                            .font(.small)
                        }
                        .frame(width: 208)
                        .contentShape(.rect)
                    }
                    .buttonStyle(BareButton())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        ["Frame \(frame.frame)", frame.seconds.map { "rendered in \(Words.clock($0))" }]
                            .compactMap(\.self).joined(separator: ", ")
                    )
                    .accessibilityAddTraits(isShown ? [.isButton, .isSelected] : .isButton)
                }
            }
            .padding(2)
        }
    }

    /// Only what was really checked. Whether the picture is right is for a person to see.
    private func checks(_ frame: JobReport.LatestFrame) -> some View {
        let details = job.details
        let isUnchecked = details?.framesUnchecked?.contains(frame.frame) == true
        let wasReset = details?.framesDuringReset?.contains(frame.frame) == true
        let isOlder = isChanged || details?.scene?.olderFrames?.contains(frame.frame) == true
        return VStack(alignment: .leading, spacing: 6) {
            Text("Frame \(frame.frame) checks").font(.strong).accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: 26) {
                check("Read back in full", isUnchecked ? "Not checked" : "Passed", isGood: !isUnchecked)
                // A job that only uses the CPU has nothing to do with it.
                if job.workload != .cpu {
                    check("GPU reset while rendering", wasReset ? "Detected" : "None seen", isGood: !wasReset)
                }
                if let isKnown = job.details?.scene?.isVersionKnown {
                    check(
                        "Scene version",
                        !isKnown ? "Not known" : isOlder ? "Older than the current one" : "Current",
                        isGood: isKnown && !isOlder)
                }
            }
        }
    }

    private func check(_ name: String, _ result: String, isGood: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).foregroundStyle(palette.quietOnStage)
            HStack(spacing: 7) {
                Light(kind: isGood ? .good : .look)
                Text(result)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct SmallFrame: View {
    let frame: JobReport.LatestFrame
    let look: String?
    @State private var picture: Pictures.Picture?

    private var key: Pictures.Key? {
        frame.file.map { .init(path: $0, at: frame.at, side: 480, look: look) }
    }

    var body: some View {
        ZStack {
            Color.hex(0x101111)
            if let picture = picture ?? key.flatMap(Pictures.shared.known) {
                Image(decorative: picture.image, scale: 1).resizable().scaledToFill()
            }
        }
        .task(id: key) { if let key, let new = await Pictures.shared.picture(key) { picture = new } }
    }
}

/// What the rest of the job will take, and the decision.
struct ReviewPanel: View {
    let job: JobReport
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                let frames = job.details?.testResults ?? []
                if let average = job.details?.timing?.averageSeconds {
                    Text("Average of \(Words.count(job.framesDone ?? frames.count, "test frame"))")
                        .foregroundStyle(
                            palette.quiet)
                    HStack(alignment: .bottom, spacing: 8) {
                        Flap(text: Words.clock(average), size: 50, height: 64, width: 110)
                        Text("per frame").foregroundStyle(palette.quiet).padding(.bottom, 4)
                    }
                    .padding(.top, 6).padding(.bottom, 10)
                    .spoken("\(Words.clock(average)) per frame")
                }
                ForEach(frames.prefix(10), id: \.frame) { frame in
                    Row("Frame \(frame.frame)", frame.seconds.map { Words.clock($0) })
                }
                if frames.count > 10 {
                    Text("The other times are below the frames.").foregroundStyle(palette.quiet)
                }
                let rest = Reading.framesLeft(job)
                Text("Remaining \(Words.count(rest, "frame"))").font(.strong)
                    .padding(.top, 16).padding(.bottom, 6).accessibilityAddTraits(.isHeader)
                if let left = job.timeLeft {
                    Text(Reading.timeLeft(left)).font(.title)
                    Text("Estimated, \(Reading.basis(left.basedOn))").foregroundStyle(palette.quiet)
                        .padding(.bottom, 6)
                }
                Row("Output folder", job.folder.map(Wording.path))
                decision.padding(.top, 16)
                NoteBox(job: job, queue: queue)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16).padding(.vertical, 14)
        }
        .background(palette.panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your decision")
    }

    @ViewBuilder private var decision: some View {
        if queue.writingAbout == job.job {
            ChangesForm(job: job, queue: queue)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if queue.hasSceneChanged(job) {
                    Button("Render new test frames") { Task { await queue.renderNewTests(of: job) } }
                        .buttonStyle(PlainButton(isOn: true))
                    Button("Approve the changed scene") {
                        Task { await queue.approve(job.job, evenIfChanged: true) }
                    }
                    .buttonStyle(PlainButton())
                } else {
                    Button("Approve and render the rest") { Task { await queue.approve(job.job) } }
                        .buttonStyle(PlainButton(isOn: true))
                }
                // Somebody who has started it themself has nobody to ask.
                if Reading.isFromAgent(job) {
                    Button("Request changes…") { queue.writingAbout = job.job }.buttonStyle(PlainButton())
                }
                Button("Cancel job") { Task { await queue.cancel(job) } }.buttonStyle(
                    PlainButton())
            }
        }
    }
}

/// What an agent should do differently. It reads that the next time it looks at its job.
struct ChangesForm: View {
    let job: JobReport
    let queue: Queue
    @Environment(\.palette) private var palette

    private var changes: Binding<String> {
        Binding {
            queue.changes[job.job] ?? ""
        } set: {
            queue.changes[job.job] = $0.isEmpty ? nil : $0
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What should change in \(job.name)?").font(.strong)
            TextField("Describe what should look different", text: changes, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(3...8)
                .padding(8)
                .background(palette.button, in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.line) }
                .modifier(Typing(queue: queue))
            Text(Self.words(job)).font(.small).foregroundStyle(palette.quiet)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Cancel job and request changes") {
                    Task { await queue.requestChanges(in: job.job) }
                }
                .buttonStyle(PlainButton(isOn: true))
                .disabled(!Self.canSend(changes.wrappedValue, about: job))
            }
            Button("Back") { queue.writingAbout = nil }.buttonStyle(PlainButton())
        }
    }

    static func canSend(_ words: String, about job: JobReport) -> Bool {
        !job.hasEnded && !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func words(_ job: JobReport) -> String {
        if job.hasEnded {
            return
                "The job has ended in the meantime, so there's nothing left to cancel. If you still need your text, copy it before you close this."
        }
        return
            "This ends the job now, but all finished frames are kept. \(job.submittedBy) will see your note the next time it looks at the job, and can then add a new one."
    }
}

/// The same for a job that renders already.
struct RequestChanges: View {
    let job: JobReport
    let queue: Queue
    @Environment(\.palette) private var palette

    /// Only for this job, whatever is on screen by the time that somebody closes it.
    private var isOpen: Binding<Bool> {
        Binding {
            queue.writingAbout == job.job
        } set: { isOpen in
            if isOpen {
                queue.writingAbout = job.job
            } else if queue.writingAbout == job.job {
                queue.writingAbout = nil
            }
        }
    }

    var body: some View {
        Button("Request changes…") { queue.writingAbout = job.job }.buttonStyle(PlainButton())
            .popover(isPresented: isOpen, arrowEdge: .bottom) {
                ChangesForm(job: job, queue: queue)
                    .padding(16).frame(width: 300).background(palette.panel).modifier(Looks())
            }
    }
}
