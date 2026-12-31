import AppKit
import BullpenCore
import BullpenProtocol
import SwiftUI

/// Every job that has ended, by day, to look through and to filter.
struct HistoryScreen: View {
    @Bindable var queue: Queue
    /// What is typed. The service hears it after a pause.
    @State private var text = ""
    /// Goes on at midnight, for the names of the days.
    @State private var today = Date()
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            filters
            if let problem = queue.problem {
                Notice(text: problem) { queue.problem = nil }.padding(.horizontal, 18).padding(.bottom, 12)
            }
            palette.line.frame(height: 1)
            if let history = queue.history {
                if queue.pastJobs.isEmpty {
                    empty.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    headings
                    palette.line.frame(height: 1)
                    list(history)
                }
                palette.line.frame(height: 1)
                Text(Self.count(history)).foregroundStyle(palette.quiet)
                    .padding(.horizontal, 18).padding(.vertical, 9)
            } else {
                AfterAMoment { SkeletonJobs(count: 8) }.padding(18).frame(
                    maxHeight: .infinity, alignment: .top)
            }
        }
        .background { Stripes() }
        .onAppear { (text, today) = (queue.historyFilter.text, Date()) }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main))
        {
            _ in today = Date()
        }
        .task(id: text) {
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
            // The service takes no more than that.
            change { $0.text = String(text.prefix(200)) }
        }
    }

    /// Another filter begins at its newest jobs.
    private func change(_ work: (inout Queue.HistoryFilter) -> Void) {
        var new = queue.historyFilter
        work(&new)
        guard new != queue.historyFilter else { return }
        new.limit = Queue.HistoryFilter.page
        queue.historyFilter = new
    }

    // MARK: Filters

    static let results: [(title: String, state: JobReport.State?)] = [
        ("All", nil), ("Completed", .finished), ("Failed", .failed), ("Cancelled", .cancelled),
    ]

    private var filters: some View {
        HStack(spacing: 8) {
            Text("History").font(.title).accessibilityAddTraits(.isHeader).padding(.trailing, 6)
            ForEach(Self.results, id: \.title) { title, state in
                let isOn = queue.historyFilter.state == state
                Button(title) { change { $0.state = state } }
                    .buttonStyle(PlainButton(isOn: isOn)).accessibilityAddTraits(isOn ? .isSelected : [])
            }
            Choice(
                title: "Submitted by", shown: queue.historyFilter.submittedBy ?? "Everyone",
                options: [("", "Everyone")] + (queue.history?.submitters ?? []).map { ($0, $0) }
            ) { name in change { $0.submittedBy = name.isEmpty ? nil : name } }
            TextField(
                "Filter by name, folder or job number", text: $text,
                prompt: Text("Name, folder or job number").foregroundStyle(palette.quiet)
            )
            .labelsHidden().textFieldStyle(.plain).autocorrectionDisabled()
            .accessibilityLabel("Filter by name, folder or job number")
            .padding(.horizontal, 10).frame(minWidth: 180, maxWidth: 320).frame(height: 32)
            .background(palette.button, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.line) }
            .modifier(Typing(queue: queue))
            Spacer(minLength: 0)
            Menu("Remove…") {
                ForEach([30, 90, 365], id: \.self) { days in
                    Button("Jobs Older Than \(days) Days…") { Task { await queue.remove(olderThan: days) } }
                }
                Divider()
                Button("All Jobs That Have Ended…") { Task { await queue.remove(olderThan: nil) } }
            }
            .menuStyle(.button).buttonStyle(PlainLook()).fixedSize()
            .modifier(FocusRing(radius: 8, outset: 3))
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    @ViewBuilder private var empty: some View {
        if queue.historyFilter.isOn {
            VStack(spacing: 10) {
                Text("No job matches").font(.title)
                Button("Clear the filters") {
                    text = ""
                    queue.historyFilter = .init()
                }
                .buttonStyle(PlainButton())
            }
        } else {
            VStack(spacing: 10) {
                Text("No jobs have ended yet").font(.title)
                Text("Every job shows up here once it ends.").foregroundStyle(palette.quiet)
            }
        }
    }

    // MARK: Jobs

    struct Day: Equatable, Identifiable {
        var title: String
        var jobs: [JobReport]
        var id: String { title }
    }
    /// In the order they came, which is newest first.
    static func days(_ jobs: [JobReport], now: Date = Date()) -> [Day] {
        jobs.reduce(into: []) { days, job in
            let title = job.endedAt.map { Reading.dayTitle($0, now: now) } ?? "Unknown day"
            if days.last?.title == title {
                days[days.count - 1].jobs.append(job)
            } else {
                days.append(Day(title: title, jobs: [job]))
            }
        }
    }

    static func count(_ history: HistoryAsk.Answer) -> String {
        let (all, shown) = (Words.count(history.count, "job"), history.jobs?.count ?? 0)
        guard shown < history.count else { return all }
        return "The newest \(shown.formatted()) of \(all)"
            + (shown >= Queue.HistoryFilter.most ? ". Use the filters to find older ones." : "")
    }

    /// They stay in place above the list. Each row says all of it to a screen reader.
    private var headings: some View {
        HStack(spacing: 14) {
            Text("Job").frame(maxWidth: .infinity, alignment: .leading)
            Text("Result").frame(width: HistoryRow.result, alignment: .leading)
            Text("Frames").frame(width: HistoryRow.frames, alignment: .leading)
            Text("Per frame").frame(width: HistoryRow.each, alignment: .leading)
            Text("Ended").frame(width: HistoryRow.ended, alignment: .trailing)
            Color.clear.frame(width: 28, height: 1)
        }
        .font(.small).foregroundStyle(palette.quiet).lineLimit(1)
        .padding(.horizontal, 18).padding(.vertical, 8)
        .accessibilityHidden(true)
    }

    private func list(_ history: HistoryAsk.Answer) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Self.days(queue.pastJobs, now: today)) { day in
                    Text(day.title).font(.strong).accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 8)
                    ForEach(day.jobs, id: \.job) { job in
                        palette.line.frame(height: 1).padding(.horizontal, 18)
                        HistoryRow(job: job, queue: queue)
                    }
                }
                if queue.pastJobs.count < history.count {
                    Color.clear.frame(height: 1).onAppear { queue.showMoreHistory() }
                        .id(queue.pastJobs.count)
                }
            }
            .padding(.bottom, 14)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Jobs that have ended")
    }
}

struct HistoryRow: View {
    /// How wide the columns are, also for their headings.
    static let (result, frames, each, ended): (CGFloat, CGFloat, CGFloat, CGFloat) = (84, 130, 84, 66)
    let job: JobReport
    let queue: Queue
    @State private var isHovered = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 14) {
            Button {
                queue.open(job.job)
            } label: {
                HStack(spacing: 14) {
                    Thumbnail(job: job)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(job.name).font(.strong)
                        Text(about).font(.small).foregroundStyle(palette.quiet)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(Reading.upper(Reading.state(job)))
                        .foregroundStyle(job.state == .failed ? palette.flagged : palette.text)
                        .frame(width: Self.result, alignment: .leading)
                    Text(Self.amount(job))
                        .frame(width: Self.frames, alignment: .leading)
                    Text(job.secondsPerFrame.map { Words.clock($0) } ?? "")
                        .foregroundStyle(palette.quiet).frame(width: Self.each, alignment: .leading)
                    Text(job.endedAt.map { Reading.time($0) } ?? "")
                        .foregroundStyle(palette.quiet).frame(width: Self.ended, alignment: .trailing)
                }
                .lineLimit(1)
                .contentShape(.rect)
            }
            .buttonStyle(BareButton())
            .help("Show this job")
            Menu {
                HistoryMenu(job: job, queue: queue)
            } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 28).contentShape(.rect)
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
            .modifier(FocusRing(radius: 4, outset: 2))
            .accessibilityLabel("More for \(job.name)")
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
        .background(isHovered ? palette.selected : .clear)
        .onHover { isHovered = $0 }
        .contextMenu { HistoryMenu(job: job, queue: queue) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken).accessibilityAddTraits(.isButton)
        .accessibilityAction { queue.open(job.job) }
        .accessibilityActions { HistoryMenu(job: job, queue: queue) }
    }

    static func amount(_ job: JobReport) -> String {
        guard let done = job.framesDone, let total = job.framesTotal else { return "" }
        return done == total ? Words.count(done, "frame") : "\(done) of \(Words.count(total, "frame"))"
    }
    /// Who it came from, and the reason if it didn't finish.
    private var about: String {
        [job.submittedBy, job.state == .finished ? nil : job.reason].compactMap(\.self).joined(
            separator: ". ")
    }
    private var spoken: String {
        [
            job.name, Reading.state(job), job.state == .finished ? nil : job.reason,
            Reading.frames(job).map { "\($0) frames" },
            job.secondsPerFrame.map { "\(Words.clock($0)) per frame" }, "submitted by \(job.submittedBy)",
            job.endedAt.map { "ended \(Reading.day($0))" },
        ].compactMap(\.self).joined(separator: ", ")
    }
}

/// What somebody can do with a job from the past.
struct HistoryMenu: View {
    let job: JobReport
    let queue: Queue

    var body: some View {
        if (job.framesDone ?? 0) > 0 {
            Button("Show Frames") {
                queue.pick(job.job)
                queue.screen = .frames
            }
        }
        Button("Show Log") { queue.logOf = Queue.OpenLog(job: job) }
        JobMenu(job: job, queue: queue)
        Divider()
        Button("Remove from History…") { Task { await queue.remove(job) } }
    }
}
