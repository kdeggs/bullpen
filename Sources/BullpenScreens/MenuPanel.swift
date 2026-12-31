import BullpenCore
import BullpenProtocol
import SwiftUI

/// The item in the menu bar: the mark, and how far the render is.
public struct MenuLabel: View {
    private let queue: Queue
    @AppStorage("theme") private var theme = Theme.system
    public init(queue: Queue) { self.queue = queue }

    public var body: some View {
        let words = Self.words(for: queue)
        HStack(spacing: 4) {
            if queue.paused == nil { Image(nsImage: Mark.menuImage) } else { Image(systemName: "pause.fill") }
            if let words { Text(words) }
        }
        .accessibilityElement(children: .ignore)
        // The app can start without its window.
        .onChange(of: theme, initial: true) { theme.apply() }
        .accessibilityLabel(Self.spoken(for: queue))
    }

    static func spoken(for queue: Queue) -> String {
        let more = queue.rendering.count - 1
        guard more > 0, let job = queue.rendering.first else {
            return ["Bullpen", words(for: queue)].compactMap(\.self).joined(separator: ", ")
        }
        return "Bullpen, \(Words.count(more + 1, "render")) running, \(job.name) \(Reading.frames(job) ?? "")"
    }

    static func words(for queue: Queue) -> String? {
        if queue.paused != nil { return "Paused" }
        guard let job = queue.rendering.first, let total = job.framesTotal, total > 0 else { return nil }
        let percent = Wording.percent(Double(job.framesDone ?? 0) / Double(total) * 100)
        // The others are in the panel.
        return queue.rendering.count > 1 ? "\(percent), \(queue.rendering.count - 1) more" : percent
    }
}

/// What opens below it.
public struct MenuPanel: View {
    private let queue: Queue
    private let open: () -> Void

    public init(queue: Queue, open: @escaping () -> Void) {
        self.queue = queue
        self.open = open
    }

    public var body: some View {
        MenuContent(queue: queue, open: open)
            .modifier(Looks())
            .frame(width: 380)
            .task { await queue.whileShown() }
    }
}

struct MenuContent: View {
    let queue: Queue
    let open: () -> Void
    /// The render that somebody wants to see large, if several run.
    @State private var picked: JobID?
    @Environment(\.palette) private var palette

    static let mostOthers = 4
    /// The large one, and the rest in the order of the queue.
    static func split(_ jobs: [JobReport], picked: JobID?) -> (main: JobReport?, others: [JobReport]) {
        let main = jobs.first { $0.job == picked } ?? jobs.first
        return (main, jobs.filter { $0.job != main?.job })
    }
    private var main: JobReport? { Self.split(queue.rendering, picked: picked).main }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch queue.connection {
            case .connected:
                if let job = main ?? queue.paused { render(job) } else { idle }
                others
                if let next = queue.next, !queue.rendering.isEmpty { upNext(next) }
                if !queue.requests.isEmpty || !queue.approvals.isEmpty { needsYou }
                // An agent has asked for it, and that stands above already.
                if let updates = queue.updates, !queue.requests.contains(where: { $0.kind == .update }) {
                    update(
                        UpdateWords(
                            menu: updates, rendering: queue.rendering, canReopen: queue.canReopen,
                            isExporting: queue.isExporting, setup: queue.setup.stepWithPrograms))
                }
                if let mac = queue.mac { numbers(mac) }
            case .looking: part { Text("Looking for the service").foregroundStyle(palette.quiet) }
            case .notRunning where queue.isUpdating:
                part {
                    Text("Installing version \(queue.coming)").font(
                        .text(15, .semibold))
                    Text("The queue and finished frames are kept.").foregroundStyle(palette.quiet)
                }
            case .notRunning, .refused:
                part {
                    Text("The Bullpen service isn't running").font(.text(15, .semibold))
                    Text("Open Bullpen to start it.").foregroundStyle(palette.quiet)
                }
            }
            if let problem = queue.problem { part { Text(problem).foregroundStyle(palette.amber) } }
            buttons
        }
        .background(palette.panel)
    }

    private func part(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .overlay(alignment: .bottom) { palette.line.frame(height: 1) }
    }

    private func render(_ job: JobReport) -> some View {
        part {
            HStack(spacing: 12) {
                Thumbnail(job: job, width: 96, height: 54)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 7) {
                        AppIcon(path: AppIcon.path(of: job.program), size: 16)
                        Text(job.name).font(.text(15, .semibold)).lineLimit(1)
                    }
                    Text(
                        job.state == .rendering
                            ? Reading.frames(job).map { "\($0) frames" } ?? "Rendering"
                            : Wording.activity(job)
                    )
                    .foregroundStyle(palette.quiet).lineLimit(2)
                }
            }
            .accessibilityElement(children: .combine)
            if let done = job.framesDone, let total = job.framesTotal {
                Seam(part: Double(done) / Double(max(1, total)))
            }
            if let left = job.timeLeft {
                Text("\(Wording.shortRange(left.leastSeconds, left.mostSeconds)) left").font(
                    .text(18, .semibold))
                Text(Wording.finish(left).map { "Estimated finish \($0)" } ?? "No estimated finish right now")
                    .foregroundStyle(palette.quiet)
            }
        }
    }

    /// What renders beside the large one. A click changes places.
    @ViewBuilder private var others: some View {
        let others = Self.split(queue.rendering, picked: picked).others
        if !others.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Also rendering").font(.strong).accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
                ForEach(others.prefix(Self.mostOthers), id: \.job) { job in
                    OtherRender(job: job) { withAnimation(.easeOut(duration: 0.18)) { picked = job.job } }
                }
                if others.count > Self.mostOthers {
                    Text("And \(others.count - Self.mostOthers) more in Bullpen").font(.small)
                        .foregroundStyle(palette.quiet).padding(.horizontal, 16).padding(.vertical, 4)
                }
            }
            .padding(.bottom, 8)
            .overlay(alignment: .bottom) { palette.line.frame(height: 1) }
        }
    }

    private var idle: some View {
        part {
            HStack(spacing: 10) {
                Light(kind: .good)
                Text("No render is running").font(.text(15, .semibold))
            }
            if let last = queue.ended.first, let end = last.endedAt {
                let how = last.state == .finished ? "was completed" : Reading.state(last)
                Text("\(last.name) \(how) \(Reading.day(end)).").foregroundStyle(palette.quiet)
            }
        }
    }

    private func upNext(_ job: JobReport) -> some View {
        part {
            Text("Next").font(.strong).accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                Ball(ground: palette.panel)
                Text(job.name).lineLimit(1)
                Spacer()
                Text(
                    job.timeLeft.map { "estimated \(Wording.shortRange($0.leastSeconds, $0.mostSeconds))" }
                        ?? ""
                )
                .foregroundStyle(palette.quiet)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func update(_ words: UpdateWords?) -> some View {
        if let words {
            part {
                HStack(alignment: .top, spacing: 10) {
                    Light(kind: words.isGood == true ? .good : .look).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(words.title).font(.strong)
                        Text(words.detail).font(.small).foregroundStyle(palette.quiet)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                HStack(spacing: 8) { UpdateButtons(words.actions, queue: queue) }.padding(.top, 6)
            }
        }
    }

    private var needsYou: some View {
        part {
            Text("Needs you").font(.strong).accessibilityAddTraits(.isHeader)
            ForEach(queue.requests.prefix(3)) { request in
                VStack(alignment: .leading, spacing: 6) {
                    Text(Reading.question(request)).font(.strong)
                    Text(Wording.asker(request) + (request.why.map { ". \($0)" } ?? ""))
                        .font(.small).foregroundStyle(palette.quiet).lineLimit(3)
                    HStack(spacing: 8) {
                        Button(Wording.allows(request)) { answer(request, true) }.buttonStyle(
                            PlainButton(isOn: true))
                        Button(Wording.declines(request)) { answer(request, false) }.buttonStyle(
                            PlainButton())
                    }
                }
                .padding(.vertical, 4)
            }
            ForEach(queue.approvals.prefix(3), id: \.job) { job in
                HStack(spacing: 10) {
                    Thumbnail(job: job, width: 60, height: 34)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(job.name).font(.strong).lineLimit(1)
                        Text(
                            job.framesDone.map { "\(Words.count($0, "test frame")) to review" }
                                ?? "Needs approval"
                        )
                        .font(.small).foregroundStyle(palette.quiet)
                    }
                    Spacer()
                    Button("Review") {
                        queue.open(job.job)
                        open()
                    }
                    .buttonStyle(PlainButton())
                    .accessibilityLabel("Review \(job.name)")
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func answer(_ request: ChangeRequest, _ allows: Bool) {
        Task { await queue.answer(request.id, allows: allows) }
    }

    private func numbers(_ mac: MacReport) -> some View {
        HStack {
            number("GPU", mac.gpuPercent.map(Wording.percent))
            number("Memory", Wording.memory(mac))
            number("Disk", mac.diskFreeBytes.map { "\(Words.disk($0)) free" })
        }
        .font(.small)
        .padding(.horizontal, 16).padding(.vertical, 11)
        .overlay(alignment: .bottom) { palette.line.frame(height: 1) }
    }

    @ViewBuilder private func number(_ name: String, _ value: String?) -> some View {
        if let value {
            HStack(spacing: 4) {
                Text(name).foregroundStyle(palette.quiet)
                Text(value)
            }
            .lineLimit(1).fixedSize()
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if let job = main, job.framesTotal != nil, job.reason == nil {
                Button("Pause job") { Task { await queue.control(job.job, .pause) } }.buttonStyle(
                    PlainButton()
                )
                .accessibilityLabel("Pause \(job.name)")
            } else if let job = queue.paused, queue.rendering.isEmpty {
                Button("Resume job") { Task { await queue.control(job.job, .resume) } }
                    .buttonStyle(PlainButton(isOn: true))
            }
            Button("Open Bullpen", action: open).buttonStyle(PlainButton())
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }.buttonStyle(PlainButton())
                .help("Jobs in the queue keep running after you quit")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

/// One render in a line, with how far it is.
private struct OtherRender: View {
    let job: JobReport
    let pick: () -> Void
    @State private var isHovered = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 10) {
                Thumbnail(job: job, width: 60, height: 34)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(job.name).font(.strong).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(job.timeLeft.map(Wording.rowTime) ?? Reading.frames(job) ?? "")
                            .font(.small).foregroundStyle(palette.quiet).fixedSize()
                    }
                    if let done = job.framesDone, let total = job.framesTotal {
                        ProgressBar(part: Double(done) / Double(max(1, total)))
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .background(isHovered ? palette.selected : .clear)
            .contentShape(.rect)
        }
        .buttonStyle(BareButton(radius: 0, outset: 0))
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(job.name), \(Reading.frames(job) ?? "rendering")")
        .accessibilityHint("Shows it large")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, pick)
    }
}
