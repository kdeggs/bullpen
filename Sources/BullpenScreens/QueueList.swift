import BullpenCore
import BullpenProtocol
import SwiftUI

/// The left column: what runs, what comes next, what waits and what is done.
struct QueueList: View {
    let queue: Queue
    let headings: Headings
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !queue.requests.isEmpty || !queue.approvals.isEmpty {
                    NeedsYou(queue: queue)
                }
                Section(
                    title: headings.running, spoken: "Running", aside: nil, jobs: queue.rendering,
                    empty: "No render is running", queue: queue)
                Section(
                    title: headings.next, spoken: "Next", aside: nil, jobs: queue.next.map { [$0] } ?? [],
                    empty: "No job is next", queue: queue)
                Section(
                    title: "Waiting", spoken: "Waiting",
                    aside: queue.waiting.isEmpty ? nil : Words.count(queue.waiting.count, "job"),
                    jobs: queue.waiting, empty: "No jobs are waiting", queue: queue)
                Section(
                    title: headings.completed, spoken: "Recent jobs", aside: nil, jobs: queue.ended,
                    empty: "Jobs appear here when they end", queue: queue,
                    more: queue.ended.isEmpty ? nil : { queue.screen = .history })
            }
            .padding(.bottom, 14)
        }
        .background { Stripes() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Queue")
    }

    private struct Section: View {
        let title: String
        let spoken: String
        let aside: String?
        let jobs: [JobReport]
        let empty: String
        let queue: Queue
        /// Shows all of them, where the list has only the last few.
        var more: (() -> Void)?
        @Environment(\.palette) private var palette

        var body: some View {
            HStack {
                Text(title).font(.strong).accessibilityLabel(spoken).accessibilityAddTraits(.isHeader)
                Spacer()
                if let aside { Text(aside).foregroundStyle(palette.quiet) }
                if let more {
                    Button("Show all", action: more).buttonStyle(BareButton()).foregroundStyle(palette.quiet)
                        .accessibilityLabel("Show all jobs that have ended")
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
            if jobs.isEmpty {
                Text(empty)
                    .foregroundStyle(palette.quiet)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(palette.line, style: StrokeStyle(dash: [3, 2]))
                    }
                    .padding(.horizontal, 16)
            }
            ForEach(jobs, id: \.job) { JobRow(job: $0, queue: queue) }
        }
    }
}

struct JobRow: View {
    let job: JobReport
    let queue: Queue
    @Environment(\.palette) private var palette

    private var isShown: Bool { queue.current == job.job }

    var body: some View {
        Button {
            queue.pick(job.job)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Thumbnail(job: job)
                VStack(alignment: .leading, spacing: 1) {
                    line(Text(job.name).font(.strong).lineLimit(1), amount)
                    line(
                        HStack(spacing: 5) {
                            AppIcon(path: AppIcon.path(of: job.program))
                            // A reason to wait is worth a second line.
                            Text(about).lineLimit(job.state == .rendering || job.hasEnded ? 1 : 2)
                        }, frames
                    )
                    .font(.small).foregroundStyle(palette.quiet)
                    if let words = Wording.rerenders(job) { Chip(text: words).padding(.top, 3) }
                    if job.state == .rendering, let done = job.framesDone, let total = job.framesTotal {
                        ProgressBar(part: Double(done) / Double(max(1, total))).padding(.top, 5)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isShown ? palette.selected : .clear)
            .contentShape(.rect)
        }
        .buttonStyle(BareButton(radius: 0, outset: 0))
        .help(job.hasEnded ? job.name : Wording.activity(job))
        .contextMenu { JobMenu(job: job, queue: queue) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(isShown ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { queue.pick(job.job) }
        .accessibilityActions { JobMenu(job: job, queue: queue) }
    }

    private func line(_ left: some View, _ right: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            left.truncationMode(.tail)
            Spacer(minLength: 0)
            if let right { Text(right).lineLimit(1).fixedSize() }
        }
    }

    /// Right of the name: how long it still takes, or how many frames came out.
    private var amount: String? {
        if job.hasEnded { return job.framesDone.map { Words.count($0, "frame") } }
        return job.timeLeft.map(Wording.rowTime)
    }

    private var about: String {
        if job.hasEnded {
            guard job.state == .finished else { return sentence(Reading.state(job)) }
            return job.secondsPerFrame.map { "\(Words.clock($0)) per frame" } ?? "Completed"
        }
        if job.state == .rendering { return job.reason ?? Wording.engine(job) ?? "Rendering" }
        return job.state == .needsApproval ? "Needs approval" : Wording.activity(job)
    }
    private var frames: String? { job.hasEnded ? job.endedAt.map { Wording.when($0) } : Reading.frames(job) }

    private var spoken: String {
        [
            job.name, Wording.rerenders(job), Wording.engine(job),
            job.hasEnded ? Reading.state(job) : Wording.activity(job),
            Reading.frames(job).map { $0.hasSuffix("frame") || $0.hasSuffix("frames") ? $0 : "\($0) frames" },
            job.hasEnded ? nil : job.timeLeft.map { "estimated \(Reading.timeLeft($0)) left" },
            "submitted by \(job.submittedBy)",
        ].compactMap(\.self).joined(separator: ", ")
    }

    private func sentence(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }
}

/// Everything that can be done with a job, for the right mouse button, the menu bar and a screen reader.
struct JobMenu: View {
    let job: JobReport
    let queue: Queue

    var body: some View {
        if !job.hasEnded {
            if job.state == .needsApproval {
                button("Approve Test Frames") { await queue.control(job.job, .approve) }
            }
            if job.state == .paused || job.state == .held {
                if job.framesInTheWay != nil { replace }
                button("Resume") { await queue.control(job.job, .resume) }
            } else if job.state != .needsApproval {
                button("Pause") { await queue.control(job.job, .pause) }
            }
            if job.state == .rendering {
                button("Stop After This Frame") { await queue.control(job.job, .stopAfterFrame) }
            } else {
                Divider()
                if queue.placement(moving: job.job, by: -1) != nil {
                    button("Move Up") { await queue.move(job.job, by: -1) }
                }
                if queue.placement(moving: job.job, by: 1) != nil {
                    button("Move Down") { await queue.move(job.job, by: 1) }
                }
                button("Run First") { await queue.place(job.job, .first) }
                button("Render in Background") { await queue.place(job.job, .background) }
                if job.placement != nil {
                    button("Place Automatically") { await queue.place(job.job, .automatic) }
                }
            }
            Divider()
            button("Cancel Job") { await queue.cancel(job) }
        } else if job.state != .finished, !Reading.isTurn(job) {
            if job.framesInTheWay != nil { replace }
            button("Resume") { await queue.control(job.job, .resume) }
        }
        if !Reading.isTurn(job) {
            if job.hasEnded, job.state != .finished { Divider() }
            button("Submit Again…") { await queue.submitAgain(job.job) }
        }
        if let folder = job.folder {
            Divider()
            Button("Show Frames in Finder") {
                NSWorkspace.shared.selectFile(job.latestFrame?.file, inFileViewerRootedAtPath: folder)
            }
        }
    }

    private var replace: some View {
        button("Replace and Resume") { await queue.control(job.job, .resumeReplacing) }
    }
    private func button(_ title: String, _ work: @escaping @MainActor () async -> Void) -> some View {
        Button(title) { Task { await work() } }
    }
}

struct ProgressBar: View {
    let part: Double
    @Environment(\.palette) private var palette

    var body: some View {
        GeometryReader { place in
            palette.line
            palette.red.frame(width: place.size.width * min(1, max(0, part)))
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

/// The image or the newest frame, small, with the icon of whoever submitted the job.
struct Thumbnail: View {
    let job: JobReport
    var width: CGFloat = 64
    var height: CGFloat = 36
    @State private var picture: Pictures.Picture?
    @Environment(\.palette) private var palette

    /// The small copy of an image shows what the script saved, also after the file has changed.
    static func key(_ job: JobReport) -> Pictures.Key? {
        if let image = job.shownImage { return ImageFile.small(image, side: 160) }
        return job.latestFrame.flatMap { frame in
            job.framesTotal == 1
                ? Pictures.only(frame, of: job, side: 160)
                : frame.file.map { .init(path: $0, at: frame.at, side: 160, look: job.look) }
        }
    }
    private var key: Pictures.Key? { Self.key(job) }

    var body: some View {
        ZStack {
            palette.button
            if let picture = picture ?? key.flatMap(Pictures.shared.known) {
                Image(decorative: picture.image, scale: 1).resizable().scaledToFill()
            } else if let icon = AppIcon.path(of: job.program) {
                AppIcon(path: icon, size: 22)
            } else if key == nil, job.hasOnlyImages {
                Image(systemName: "terminal").font(.system(size: height * 0.45))
                    .foregroundStyle(palette.quiet)
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .overlay(alignment: .bottomTrailing) {
            AppIcon(path: AppIcon.path(of: job.submittedBy), size: 17).offset(x: 4, y: 4)
        }
        .task(id: key) {
            guard let key else {
                picture = nil
                return
            }
            if let new = await Pictures.shared.picture(key) { picture = new }
        }
    }
}
