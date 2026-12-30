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
    }
    var bars: [Bar] = []
    /// From 0 to 1.
    var part: Double?
    /// The job in nine innings, with the average time per frame in each.
    var innings: [Double?] = []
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
            bars.append(Bar(frames: some.first!...some.last!, seconds: took, isSlow: (took ?? 0) > slow))
        }
        part = done.map { Double($0) / Double(all.count) }
        guard all.count >= 9 else { return }
        let nine = cut(into: 9)
        innings = nine.map(average)
        inning = rendering.flatMap { frame in nine.firstIndex { $0.contains(frame) } }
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
    /// The bar somebody picked. Otherwise the newest frame.
    @State private var picked: Int?
    @Environment(\.palette) private var palette
    @FocusState private var isFocused: Bool

    private var newest: Int? {
        job.latestFrame.flatMap { last in timing.bars.firstIndex { $0.frames.contains(last.frame) } }
    }
    private var index: Int? { picked ?? newest }
    private var words: String { index.flatMap(timing.words) ?? "No frame times yet" }

    var body: some View {
        HStack(alignment: .bottom, spacing: 18) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Time per frame").font(.text(12, .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text(words).font(.small)
                }
                .lineLimit(1)
                chart.frame(height: 78).padding(.top, 6)
                Seam(part: timing.part ?? 0)
                    .accessibilityHidden(false).spoken(
                        "\(job.framesDone ?? 0) of \(job.framesTotal ?? 0) frames finished")
                if !timing.innings.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        innings
                        Text("Average per frame, by ninth of the job").font(.small)
                            .foregroundStyle(palette.quiet).lineLimit(1).accessibilityHidden(true)
                    }
                    .padding(.top, 4)
                }
            }
            // In line with the boxes beside it, and not with the words below them.
            counts.frame(width: 236).padding(.bottom, timing.innings.isEmpty ? 0 : 20)
        }
        .onChange(of: job.job) { picked = nil }
    }

    private var chart: some View {
        Canvas { context, size in
            let most = timing.bars.compactMap(\.seconds).max() ?? 1
            let step = size.width / Double(max(1, timing.bars.count))
            let gap = step > 3 ? 1.0 : step > 1.5 ? 0.5 : 0
            for (place, bar) in timing.bars.enumerated() {
                let height = bar.seconds.map { max(2, $0 / most * size.height) } ?? 2
                let color =
                    bar.seconds == nil
                    ? palette.line : place == index ? palette.text : bar.isSlow ? palette.amber : palette.bar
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
                        pick(Int(drag.location.x / max(1, place.size.width) * Double(timing.bars.count)))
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
            case .left: pick((index ?? 0) - 1)
            case .right: pick((index ?? -1) + 1)
            default: break
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Time per frame")
        .accessibilityValue(words)
        .accessibilityAdjustableAction { direction in pick((index ?? 0) + (direction == .increment ? 1 : -1))
        }
    }

    private func pick(_ index: Int) {
        guard !timing.bars.isEmpty else { return }
        picked = min(timing.bars.count - 1, max(0, index))
    }

    private var innings: some View {
        HStack(spacing: 4) {
            ForEach(Array(timing.innings.enumerated()), id: \.offset) { index, seconds in
                Flap(text: seconds.map(Self.short) ?? "", isLit: index == timing.inning)
            }
        }
        .spoken(
            "Average time per frame in each ninth of the job: "
                + timing.innings.compactMap { $0.map(Words.clock) }.joined(separator: ", ")
        )
        .help("Average time per frame in each ninth of the job")
    }

    /// A flap has room for four digits.
    private static func short(_ seconds: Double) -> String {
        seconds >= 3600 ? "\(Int(seconds / 3600)) h" : Words.clock(seconds)
    }

    private var counts: some View {
        HStack(spacing: 4) {
            count("Rendered", job.framesDone ?? 0)
            count("Re-rendered", job.details?.framesRerendered?.count ?? 0)
            count("Failed", job.details?.framesFailed?.count ?? 0)
        }
    }

    private func count(_ name: String, _ number: Int) -> some View {
        VStack(spacing: 4) {
            Text(name).font(.small).foregroundStyle(palette.quietOnStage).lineLimit(1)
            Flap(text: number.formatted())
        }
        .spoken("\(name), \(number)")
    }
}
