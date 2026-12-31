import BullpenCore
import BullpenProtocol
import SwiftUI

/// How long each frame took, in the order of the frames, with the seam as the progress of the job.
struct Timing: Equatable {
    struct Bar: Equatable {
        /// Usually one frame. A long job puts several into one bar.
        var frames: ClosedRange<Int>
        /// On average, `nil` while none of them is finished.
        var seconds: Double?
        var isSlow = false
        /// The first of them that is finished.
        var finished: Int?
    }
    var bars: [Bar] = []
    /// From 0 to 1.
    var part: Double?
    /// The job in nine innings, with the average time per frame in each.
    var innings: [Double?] = []
    /// The first and the last frame of each.
    var inningFrames: [ClosedRange<Int>] = []
    /// The inning that is being rendered.
    var inning: Int?

    static let mostBars = 240

    init(frames: FrameSet?, times: [JobReport.Details.FrameTime], rendering: Int?, done: Int?) {
        guard let frames, !frames.isEmpty else { return }
        let all = Array(frames.frames)
        let seconds = Dictionary(times.map { ($0.frame, $0.seconds) }, uniquingKeysWith: { $1 })
        func average(_ some: ArraySlice<Int>) -> Double? {
            let known = some.compactMap { seconds[$0] }
            return known.isEmpty ? nil : known.reduce(0, +) / Double(known.count)
        }
        func cut(into count: Int) -> [ArraySlice<Int>] {
            (0..<count).map { index -> ArraySlice<Int> in
                all[(index * all.count / count)..<((index + 1) * all.count / count)]
            }
        }
        // Half as long again as the usual frame stands out.
        let sorted = times.map(\.seconds).sorted()
        let slow = times.count >= 5 ? 1.5 * sorted[sorted.count / 2] : .infinity
        for some in cut(into: min(all.count, Self.mostBars)) {
            let took = average(some)
            bars.append(
                Bar(
                    frames: some.first!...some.last!, seconds: took, isSlow: (took ?? 0) > slow,
                    finished: some.first { seconds[$0] != nil }))
        }
        part = done.map { Double($0) / Double(all.count) }
        guard all.count >= 9 else { return }
        let nine = cut(into: 9)
        innings = nine.map(average)
        inningFrames = nine.map { $0.first!...$0.last! }
        inning = rendering.flatMap { frame in nine.firstIndex { $0.contains(frame) } }
    }

    /// The next bar with something to see, in one direction. Unfinished ones are left out.
    func next(from index: Int?, by step: Int) -> Int? {
        let start = index.map { $0 + step } ?? (step > 0 ? 0 : bars.count - 1)
        return stride(from: start, through: step > 0 ? bars.count - 1 : 0, by: step).first {
            bars.indices.contains($0) && bars[$0].finished != nil
        }
    }

    /// What the frame or frames of a bar took, in words.
    func words(for index: Int) -> String? {
        guard bars.indices.contains(index) else { return nil }
        let bar = bars[index]
        let name =
            bar.frames.count == 1 || bar.frames.lowerBound == bar.frames.upperBound
            ? "Frame \(bar.frames.lowerBound)" : "Frames \(bar.frames.lowerBound) to \(bar.frames.upperBound)"
        guard let seconds = bar.seconds else { return "\(name): no render time" }
        return
            "\(name): \(Words.clock(seconds)) \(bars.count == 1 || name.hasPrefix("Frame ") ? "to render" : "per frame")"
    }
}

struct TimingView: View {
    let job: JobReport
    let timing: Timing
    /// The frame that somebody looks at instead of the newest one.
    let picked: Int?
    let pick: (Int) -> Void
    @Environment(\.palette) private var palette
    @FocusState private var isFocused: Bool

    private var newest: Int? {
        job.latestFrame.flatMap { bar(of: $0.frame) }
    }
    private func bar(of frame: Int) -> Int? { timing.bars.firstIndex { $0.frames.contains(frame) } }
    private var index: Int? { picked.flatMap(bar) ?? newest }
    /// The times are on their way.
    private var isLoading: Bool { job.details == nil }
    /// Known before them.
    var part: Double {
        timing.part
            ?? job.framesTotal.map { $0 > 0 ? Double(job.framesDone ?? 0) / Double($0) : 0 } ?? 0
    }
    var words: String {
        if isLoading { return "" }
        return index.flatMap(timing.words) ?? (job.hasEnded ? "No frame times" : "No frame times yet")
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 18) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Time per frame").font(.text(12, .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text(words).font(.small)
                }
                .lineLimit(1)
                chart.frame(height: 78).padding(.top, 6).help(
                    timing.bars.contains { $0.frames.count > 1 }
                        ? "Click a bar to see its first finished frame" : "Click a bar to see its frame")
                Seam(part: part)
                    .accessibilityHidden(false).spoken(
                        "\(job.framesDone ?? 0) of \(job.framesTotal ?? 0) frames finished")
                if hasInnings {
                    VStack(alignment: .leading, spacing: 6) {
                        innings
                        Text("The job in nine parts, with the average time per frame in each").font(.small)
                            .foregroundStyle(palette.quietOnStage).lineLimit(1).accessibilityHidden(true)
                    }
                    .padding(.top, 4)
                }
            }
            // In line with the boxes beside it, and not with the words below them.
            counts.frame(width: 236).padding(.bottom, hasInnings ? 40 : 0)
        }
    }

    /// Also before they are there, so that nothing moves when they come.
    private var hasInnings: Bool { !timing.innings.isEmpty || isLoading && (job.framesTotal ?? 0) >= 9 }

    private var chart: some View {
        Canvas { context, size in
            let most = timing.bars.compactMap(\.seconds).max() ?? 1
            let step = size.width / Double(max(1, timing.bars.count))
            let gap = step > 3 ? 1.0 : step > 1.5 ? 0.5 : 0
            for (place, bar) in timing.bars.enumerated() {
                let height = bar.seconds.map { max(2, $0 / most * size.height) } ?? 2
                let color =
                    bar.seconds == nil
                    ? palette.line
                    : place == index ? palette.text : bar.isSlow ? palette.flagged : palette.bar
                context.fill(
                    Path(
                        CGRect(
                            x: Double(place) * step, y: size.height - height, width: max(0.5, step - gap),
                            height: height)), with: .color(color))
            }
        }
        .contentShape(.rect)
        .overlay {
            GeometryReader { place in
                Color.clear.contentShape(.rect).gesture(
                    DragGesture(minimumDistance: 0).onChanged { drag in
                        go(to: Int(drag.location.x / max(1, place.size.width) * Double(timing.bars.count)))
                    })
            }
        }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .overlay {
            if isFocused { RoundedRectangle(cornerRadius: 3).stroke(palette.text, lineWidth: 2).padding(-4) }
        }
        .onMoveCommand { direction in
            switch direction {
            case .left: step(by: -1)
            case .right: step(by: 1)
            default: break
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Time per frame")
        .accessibilityValue(words)
        .accessibilityAdjustableAction { direction in
            step(by: direction == .increment ? 1 : -1)
        }
    }

    private func step(by step: Int) {
        if let next = timing.next(from: index, by: step) { go(to: next) }
    }
    /// Shows the frame of a bar, or the first finished one of several.
    private func go(to index: Int) {
        guard !timing.bars.isEmpty else { return }
        let bar = timing.bars[min(timing.bars.count - 1, max(0, index))]
        // Nothing to see there yet.
        guard let frame = bar.finished, frame != picked else { return }
        pick(frame)
    }

    private var innings: some View {
        HStack(spacing: 4) {
            ForEach(0..<9, id: \.self) { index in
                let isKnown = timing.innings.indices.contains(index)
                VStack(spacing: 3) {
                    Flap(
                        text: isKnown ? timing.innings[index].map(Self.short) ?? "" : "",
                        isLit: index == timing.inning, turns: true)
                    Text(isKnown ? Self.frames(timing.inningFrames[index]) : " ").font(.small).lineLimit(1)
                        .minimumScaleFactor(0.7).foregroundStyle(palette.quietOnStage)
                }
            }
        }
        .spoken(
            "The job in nine parts, with the average time per frame: "
                + zip(timing.inningFrames, timing.innings).compactMap { frames, seconds in
                    seconds.map { "frames \(frames.lowerBound) to \(frames.upperBound), \(Words.clock($0))" }
                }.joined(separator: "; ")
        )
        .help(
            "If one part is slower than the others, that's where the scene gets heavy. The red one is rendering now"
        )
    }
    private static func frames(_ range: ClosedRange<Int>) -> String {
        range.count == 1 ? "\(range.lowerBound)" : "\(range.lowerBound)-\(range.upperBound)"
    }

    /// A flap has room for four digits.
    private static func short(_ seconds: Double) -> String {
        seconds >= 3600 ? "\(Int(seconds / 3600)) h" : Words.clock(seconds)
    }

    private var counts: some View {
        HStack(spacing: 4) {
            count("Rendered", job.framesDone ?? 0)
            count("Re-rendered", isLoading ? nil : job.details?.framesRerendered?.count ?? 0)
            count("Failed", isLoading ? nil : job.details?.framesFailed?.count ?? 0)
        }
    }

    private func count(_ name: String, _ number: Int?) -> some View {
        VStack(spacing: 4) {
            Text(name).font(.small).foregroundStyle(palette.quietOnStage).lineLimit(1)
            Flap(text: number?.formatted() ?? "", turns: true)
        }
        .spoken(number.map { "\(name), \($0)" } ?? name)
    }
}
