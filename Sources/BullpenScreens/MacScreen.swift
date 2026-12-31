import BullpenCore
import BullpenProtocol
import SwiftUI

/// How this Mac is doing, what uses it, and what could run now.
struct MacScreen: View {
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            if let mac = queue.mac {
                VStack(alignment: .leading, spacing: 12) {
                    title(mac)
                    HStack(spacing: 12) { charts(mac) }.fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .top, spacing: 12) {
                        CanRun(queue: queue, mac: mac)
                        if let programs = mac.programs {
                            InUse(programs: programs)
                        } else {
                            coming("In use by", 3)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .top, spacing: 12) {
                        History(jobs: queue.ended)
                        if let issues = queue.issues {
                            Issues(answer: issues, queue: queue)
                        } else {
                            coming("Recent issues", 2)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .top, spacing: 12) {
                        if let space = queue.space {
                            DiskBox(answer: space, queue: queue)
                        } else {
                            coming("Disk", 4)
                        }
                        Readings(mac: mac)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
            } else {
                AfterAMoment {
                    VStack(alignment: .leading, spacing: 12) {
                        Skeleton(width: 220, height: 20)
                        HStack(spacing: 12) {
                            ForEach(0..<4, id: \.self) { _ in Skeleton(height: 182, radius: 0) }
                        }
                        ForEach(0..<2, id: \.self) { _ in
                            HStack(spacing: 12) {
                                ForEach(0..<2, id: \.self) { _ in Skeleton(height: 190, radius: 0) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Stripes() }
    }

    /// Keeps the place of a box whose answer takes longer, so that the others don't move.
    private func coming(_ title: String, _ rows: Int) -> some View {
        Box(title: title) { AfterAMoment { SkeletonRows(count: rows) }.padding(.top, 8) }
    }

    private func title(_ mac: MacReport) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text([mac.model ?? "This Mac", mac.chip].compactMap(\.self).joined(separator: ", "))
                .font(.title).accessibilityAddTraits(.isHeader)
            Spacer()
            let facts = [
                "\(Words.memory(mac.memoryTotalBytes)) memory", mac.cpuCores.map { "\($0) CPU cores" },
                mac.gpuCores.map { "\($0) GPU cores" }, mac.system,
            ].compactMap(\.self).joined(separator: ", ")
            Text("\(facts). Charts show the last 5 minutes.").foregroundStyle(palette.quiet)
        }
        .lineLimit(1)
    }

    @ViewBuilder private func charts(_ mac: MacReport) -> some View {
        let history = mac.history ?? []
        if let gpu = mac.gpuPercent {
            Reader(
                name: "GPU", aside: mac.gpuCores.map { "\($0) cores" }, value: Wording.whole(gpu), unit: "%",
                points: history.map { ($0.at, $0.gpuPercent) }, most: 100)
        }
        let used = mac.memoryUsedBytes ?? (mac.memoryTotalBytes - mac.memoryAvailableBytes)
        let (amount, unit) = Self.parts(Words.memory(used))
        Reader(
            name: "Memory", aside: "of \(Words.memory(mac.memoryTotalBytes))", value: amount, unit: unit,
            points: history.map { ($0.at, $0.memoryUsedBytes.map(Double.init)) },
            most: Double(mac.memoryTotalBytes))
        if let watts = mac.systemWatts ?? mac.gpuWatts {
            let isWhole = mac.systemWatts != nil
            let points = history.map { ($0.at, isWhole ? $0.systemWatts : $0.gpuWatts) }
            Reader(
                name: "Power", aside: isWhole ? "whole Mac" : "GPU", value: Wording.whole(watts), unit: "W",
                points: points, most: max(20, (points.compactMap(\.1).max() ?? watts) * 1.25))
        }
        if let cpu = mac.cpuPercent {
            Reader(
                name: "CPU", aside: mac.cpuCores.map { "\($0) cores" }, value: Wording.whole(cpu), unit: "%",
                points: history.map { ($0.at, $0.cpuPercent) }, most: 100)
        }
    }

    private static func parts(_ amount: String) -> (String, String) {
        let parts = amount.split(separator: " ")
        // The flaps show whole numbers.
        let number = Double(parts.first ?? "0").map(Wording.whole) ?? "0"
        return (number, parts.last.map(String.init) ?? "")
    }
}

/// One number on flaps, with its last minutes below.
private struct Reader: View {
    let name: String
    let aside: String?
    let value: String
    let unit: String
    let points: [(at: Date, value: Double?)]
    let most: Double
    @Environment(\.palette) private var palette

    var body: some View {
        Box(title: name, aside: aside) {
            Digits(text: value, unit: unit).padding(.top, 8)
            Curve(points: points, most: most, now: Date()).frame(height: 74).padding(.top, 8)
        }
        .spoken(
            [name, "\(value) \(unit == "%" ? "percent" : unit)", aside].compactMap(\.self).joined(
                separator: ", "))
    }
}

/// Readings over time. Where there was no reading, there is no line.
struct Curve: View {
    let points: [(at: Date, value: Double?)]
    let most: Double
    let now: Date
    nonisolated static let length: TimeInterval = 300
    /// The service reads every 10 seconds during a render. Anything longer is a gap.
    nonisolated static let longestStep: TimeInterval = 25
    @Environment(\.palette) private var palette

    /// Stretches without a gap, with both sides from 0 to 1.
    nonisolated static func stretches(_ points: [(at: Date, value: Double?)], most: Double, now: Date)
        -> [[CGPoint]]
    {
        var found: [[CGPoint]] = []
        var last: Date?
        for (at, value) in points {
            guard let value, now.timeIntervalSince(at) <= length else { continue }
            let point = CGPoint(
                x: 1 - max(0, now.timeIntervalSince(at)) / length, y: min(1, max(0, value / max(most, 1e-9))))
            if let last, at.timeIntervalSince(last) <= longestStep {
                found[found.count - 1].append(point)
            } else {
                found.append([point])
            }
            last = at
        }
        return found
    }

    var body: some View {
        Canvas { context, size in
            for stretch in Self.stretches(points, most: most, now: now) where stretch.count > 1 {
                let places = stretch.map {
                    CGPoint(x: $0.x * size.width, y: 1 + (1 - $0.y) * (size.height - 2))
                }
                let line = Path { $0.addLines(places) }
                var ground = line
                ground.addLine(to: CGPoint(x: places.last!.x, y: size.height))
                ground.addLine(to: CGPoint(x: places[0].x, y: size.height))
                ground.closeSubpath()
                context.fill(ground, with: .color(palette.chartFill))
                context.stroke(line, with: .color(palette.text), lineWidth: 1.5)
            }
        }
        .overlay(alignment: .bottom) { palette.line.frame(height: 1) }
    }
}

/// Rows and columns with a line between the rows.
private struct Table<Item, Cells: View>: View {
    let columns: [String]
    let items: [Item]
    /// A row as one sentence.
    let spoken: (Item) -> [String?]
    @ViewBuilder let cells: (Item) -> Cells
    @Environment(\.palette) private var palette

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 22, verticalSpacing: 0) {
            GridRow {
                ForEach(columns, id: \.self) { Text($0).foregroundStyle(palette.quiet).padding(.vertical, 7) }
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                palette.line.frame(height: 1).gridCellUnsizedAxes(.horizontal)
                GridRow { cells(item) }.padding(.vertical, 7)
            }
        }
        .lineLimit(1)
        .padding(.top, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityChildren {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Text(spoken(item).compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", "))
            }
        }
    }
}

private struct CanRun: View {
    let queue: Queue
    let mac: MacReport
    @Environment(\.palette) private var palette

    var body: some View {
        let jobs = queue.rendering + [queue.next].compactMap(\.self) + queue.waiting
        let outside = mac.rendering.filter { $0.job == nil }.map(\.name)
        Box(title: "What can run right now") {
            if let hold = mac.hold { Text(hold).foregroundStyle(palette.amber).padding(.top, 8) }
            if !outside.isEmpty {
                Text(Wording.outside(outside)).foregroundStyle(palette.amber).padding(.top, 8)
            }
            if jobs.isEmpty {
                Text("The queue is empty")
                    .foregroundStyle(palette.quiet).padding(.top, 8)
            } else {
                Table(
                    columns: ["Job", "Needs", "Right now"], items: Array(jobs.prefix(6)),
                    spoken: { [$0.name, "needs \(Wording.needs($0))", Wording.activity($0)] }
                ) { job in
                    Text(job.name).font(.strong)
                    Text(Wording.needs(job))
                    HStack(spacing: 8) {
                        Light(kind: job.state == .rendering ? .good : job.needsAnswer == true ? .off : .look)
                        Text(Wording.activity(job)).truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(Wording.activity(job))
                }
            }
        }
    }
}

private struct InUse: View {
    let programs: [MacReport.Program]

    var body: some View {
        Box(title: "In use by", aside: "your account") {
            Table(
                columns: ["Program", "CPU, 100% per core", "Memory"], items: Array(programs.prefix(6)),
                spoken: { program in
                    [
                        program.name, program.cpuPercent.map { "CPU \(Wording.percent($0))" },
                        "memory \(Words.memory(program.memoryBytes))",
                    ]
                }
            ) { program in
                HStack(spacing: 8) {
                    AppIcon(path: program.app, size: 14)
                    Text(program.name).font(.strong)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(Words.count(program.processes, "process", "processes"))
                Text(program.cpuPercent.map(Wording.percent) ?? "").help("100% is one CPU core")
                Text(Words.memory(program.memoryBytes))
            }
        }
    }
}

private struct History: View {
    let jobs: [JobReport]
    @Environment(\.palette) private var palette

    var body: some View {
        Box(title: "Recent renders") {
            if jobs.isEmpty {
                Text("Finished renders appear here").foregroundStyle(palette.quiet).padding(.top, 8)
            } else {
                Table(
                    columns: ["Render", "Engine", "Frames", "Per frame", "Ended"],
                    items: Array(jobs.prefix(6)),
                    spoken: { job in
                        [
                            job.name, job.engine.map(Reading.engine),
                            Reading.frames(job).map { "\($0) frames" },
                            job.secondsPerFrame.map { "\(Words.clock($0)) per frame" }, Reading.state(job),
                            job.endedAt.map { Wording.when($0) },
                        ]
                    }
                ) {
                    job in
                    Text(job.name).font(.strong).frame(maxWidth: .infinity, alignment: .leading)
                    Text(job.engine.map(Reading.engine) ?? "")
                    Text(Reading.frames(job) ?? "")
                    Text(job.secondsPerFrame.map { Words.clock($0) } ?? "")
                    Text(Wording.end(job))
                }
            }
        }
    }
}

struct Issues: View {
    let answer: IssuesAsk.Answer
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        Box(title: "Recent issues", aside: "last \(answer.days) days") {
            if answer.issues.isEmpty {
                Text("No issues").foregroundStyle(palette.quiet).padding(.top, 8)
            }
            ForEach(Array(Self.shown(answer.issues).enumerated()), id: \.offset) { _, issue in
                palette.line.frame(height: 1).padding(.top, 8)
                if let job = issue.job {
                    Button {
                        Task { await queue.openLog(of: job) }
                    } label: {
                        row(issue).contentShape(.rect)
                    }
                    .buttonStyle(BareButton())
                    .help("Open the log of this job")
                } else {
                    row(issue)
                }
            }
        }
    }

    /// Every job in a hot night has an entry, and they must not push a crash off the screen.
    static func shown(_ issues: [IssuesAsk.Issue]) -> [IssuesAsk.Issue] {
        var kinds: Set<String> = []
        let isRepeated = issues.map { issue in
            ["hot", "low_memory"].contains(issue.kind) && !kinds.insert(issue.kind).inserted
        }
        let first = zip(issues, isRepeated).filter { !$1 }.map(\.0)
        let rest = zip(issues, isRepeated).filter(\.1).map(\.0)
        return (first + rest).prefix(4).sorted { $0.at > $1.at }
    }

    private func row(_ issue: IssuesAsk.Issue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Light(kind: .look)
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text(issue.name ?? "This Mac").font(.strong)
                    Spacer()
                    Text(Wording.when(issue.at)).foregroundStyle(palette.quiet)
                }
                Text(issue.text).font(.small).foregroundStyle(palette.quiet).lineLimit(2)
            }
        }
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
    }
}

/// Everything else the Mac says. What it doesn't have isn't there.
private struct Readings: View {
    let mac: MacReport

    var body: some View { Box(title: "Readings") { MacRows(mac: mac).padding(.top, 4) } }
}

private struct MacRows: View {
    let mac: MacReport

    var body: some View {
        VStack(spacing: 0) {
            Row("GPU temperature", mac.gpuTemperature.map { "\(Wording.whole($0)) °C" })
            Row("CPU temperature", mac.cpuTemperature.map { "\(Wording.whole($0)) °C" })
            ForEach(Array((mac.fans ?? []).enumerated()), id: \.offset) { index, fan in
                Row(
                    (mac.fans?.count ?? 0) > 1 ? "Fan \(index + 1)" : "Fan",
                    fan.rpm == 0 ? "off" : "\(fan.rpm.formatted()) rpm")
            }
            Row("GPU power", mac.gpuWatts.map { "\(Wording.whole($0)) W" })
            Row("CPU power", mac.cpuWatts.map { "about \(Wording.whole($0)) W" })
            Row(
                "Disk",
                mac.diskFreeBytes.flatMap { free in
                    mac.diskTotalBytes.map { "\(Words.disk(free)) free of \(Words.disk($0))" }
                })
            Row("Battery", Wording.battery(mac))
            Row(
                "GPU resets",
                mac.areGPUResetsHidden == true
                    ? "Only an administrator can see them"
                    : mac.gpuResetAt.map { "Last one \(Reading.day($0))" })
        }
    }
}

/// The Mac beside an empty queue.
struct MacColumn: View {
    let mac: MacReport
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("This Mac").font(.strong).accessibilityAddTraits(.isHeader)
                Text(
                    [mac.model, mac.chip, Words.memory(mac.memoryTotalBytes)].compactMap(\.self).joined(
                        separator: ", ")
                )
                .foregroundStyle(palette.quiet).padding(.bottom, 8)
                Row("GPU", mac.gpuPercent.map(Wording.percent), isStrong: true)
                Row("CPU", mac.cpuPercent.map(Wording.percent), isStrong: true)
                Row("Memory", Wording.memory(mac), isStrong: true)
                MacRows(mac: mac)
                Row("System", mac.system)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
        }
        .background(palette.panel)
    }
}
