import Foundation

/// Works out how long the rest of a render takes, from the frames that are finished.
///
/// The answer is a range. It should hold the real time at least 8 times out of 10, and be no wider than it has to be for
/// that. A shot whose frames all take the same time gets a narrow one, and a shot with heavy passages a wide one.
public struct TimeEstimate: Hashable, Sendable {
    public struct Frame: Hashable, Sendable {
        public var number: Int
        public var seconds: Double
        public init(_ number: Int, seconds: Double) {
            self.number = number
            self.seconds = seconds
        }
    }

    /// The frame that is rendering now.
    public struct Current: Hashable, Sendable {
        public var number: Int
        public var elapsed: Double
        /// How much of it is done, from 0 to 1, if the render program says.
        public var progress: Double?
        public init(_ number: Int, elapsed: Double, progress: Double? = nil) {
            self.number = number
            self.elapsed = max(0, elapsed)
            self.progress = progress
        }

        /// What it still needs.
        fileprivate func rest(usual: Double, below: Double, above: Double) -> ClosedRange<Double> {
            // The first samples are too few to go by, and include getting the scene ready.
            if let progress, progress >= 0.2, progress <= 1 {
                let rest = elapsed / progress - elapsed
                return rest * 0.85...rest * 1.15
            }
            let least = max(0, usual * exp(-below) - elapsed)
            // One that is over its time may end at any moment, or go on for a while. The longer it has been, the longer.
            let most = max(usual * exp(above) - elapsed, elapsed > usual ? elapsed / 2 : 0)
            return least...max(least, most)
        }
    }

    public var least: Double
    public var most: Double

    /// Below this, a range would only be a guess.
    public static let framesNeeded = 3

    /// - Parameters:
    ///   - done: Finished frames, in the order they finished.
    ///   - left: Frames that aren't finished, with the one that is rendering.
    ///   - loading: Seconds until the program is ready, if it isn't open.
    /// - Returns: Nil with fewer than `framesNeeded` frames.
    public init?(done: [Frame], left: FrameSet, current: Current? = nil, loading: Double = 0) {
        let done = done.filter { $0.seconds > 0 }
        guard done.count >= Self.framesNeeded else { return nil }
        guard left.count > 0 else {
            (least, most) = (0, 0)
            return
        }
        let ordered = done.sorted { $0.number < $1.number }
        // The frame that is rendering says more about itself than the others do.
        let left = current.map { left.subtracting(FrameSet([$0.number])) } ?? left
        let within = left.intersection(FrameSet(ordered[0].number...ordered[ordered.count - 1].number))
        let between = within.frames.compactMap { Self.time(of: $0, between: ordered) }
        let beyond = left.count - between.count
        let recent = Recent(done.map(\.seconds))
        (least, most) = (loading, loading)
        if beyond > 0 {
            let doubt = recent.doubt(ahead: beyond)
            least += Double(beyond) * recent.level * exp(-doubt.below)
            most += Double(beyond) * recent.level * exp(doubt.above)
        }
        if !between.isEmpty {
            let (sum, doubt) = (between.reduce(0, +), Self.doubt(of: between.count, between: ordered))
            least += sum * exp(-doubt)
            most += sum * exp(doubt)
        }
        guard let current else { return }
        let own = Self.time(of: current.number, between: ordered)
        let doubt = own.map { _ in Self.doubt(of: 1, between: ordered) }
        let rest = current.rest(
            usual: own ?? recent.level, below: doubt ?? recent.doubt(ahead: 1).below,
            above: doubt ?? recent.doubt(ahead: 1).above)
        least += rest.lowerBound
        most += rest.upperBound
    }

    // MARK: Between finished frames

    /// What a frame takes that lies between two finished ones. A shot usually changes gradually.
    private static func time(of number: Int, between ordered: [Frame]) -> Double? {
        var (low, high) = (0, ordered.count)
        while low < high {
            let middle = (low + high) / 2
            if ordered[middle].number <= number { low = middle + 1 } else { high = middle }
        }
        guard low > 0, low < ordered.count else { return nil }
        let (before, after) = (ordered[low - 1], ordered[low])
        let part = Double(number - before.number) / Double(after.number - before.number)
        return exp((1 - part) * log(before.seconds) + part * log(after.seconds))
    }

    private static func doubt(of count: Int, between ordered: [Frame]) -> Double {
        let logs = ordered.map { log($0.seconds) }
        let change = Self.change(logs, apart: 1)
        // Nothing here says how the shot goes between two frames that are far apart, so this is a little wider.
        return limited(
            change / Double(logs.count) + change / 2 / Double(count) + 0.15 * 0.15 / Double(logs.count),
            reach: 1.5)
    }

    /// The mean square of how much two frames differ that finished this far apart.
    fileprivate static func change(_ logs: [Double], apart: Int) -> Double {
        let count = logs.count - apart
        return (0..<count).reduce(0) { sum, index in
            let difference = logs[index + apart] - logs[index]
            return sum + difference * difference
        } / Double(count)
    }

    /// From a variance to how far the range goes, as a factor on either side.
    fileprivate static func limited(_ variance: Double, reach: Double = 1.3) -> Double {
        min(0.8, max(0.03, reach * variance.squareRoot()))
    }

    // MARK: Beyond them

    /// What the last frames say about the next ones.
    private struct Recent {
        /// Seconds per frame. Each frame counts half as much as the one 8 after it, so the estimate follows the Mac.
        let level: Double
        private let logs: [Double]
        private let count: Int
        private let weight: Double

        private static let half = 8.0
        /// A few frames say little about how a shot goes on, however alike they are.
        static let unknown = 0.12 * 0.12

        init(_ times: [Double]) {
            let last = times.suffix(9).sorted()
            let middle = (last[(last.count - 1) / 2] + last[last.count / 2]) / 2
            // Older frames count next to nothing. One frame that got stuck doesn't make all others slow.
            let capped = times.suffix(200).map { min($0, middle * 2.5) }
            let weights = capped.indices.map { pow(0.5, Double(capped.count - 1 - $0) / Self.half) }
            let sum = weights.reduce(0, +)
            level = zip(weights, capped).reduce(0) { $0 + $1.0 * $1.1 } / sum
            weight = sum * sum / weights.reduce(0) { $0 + $1 * $1 }
            logs = capped.suffix(40).map { log($0) }
            count = times.count
        }

        /// Frames differ in three ways. Some differ from their neighbors at random, which evens out over many frames. Some
        /// shots drift back and forth, which doesn't: the further ahead, the further off. Comparing frames next to each
        /// other with frames further apart tells one from the other. And some get heavier or lighter all the time. Then
        /// the range opens on that side.
        func doubt(ahead: Int) -> (below: Double, above: Double) {
            let apart = min(6, logs.count - 1)
            let near = TimeEstimate.change(logs, apart: 1)
            let drift = max(0, TimeEstimate.change(logs, apart: apart) - near) / Double(max(1, apart - 1))
            let noise = max(0, near - drift) / 2
            let frames = Double(ahead)
            let both = TimeEstimate.limited(
                noise / weight + noise / frames
                    + max(drift, Self.unknown / Double(count)) * (frames + Self.half) / 3)
            let trend = min(0.9, abs(trend) * frames)
            return self.trend > 0 ? (both, both + trend) : (both + trend, both)
        }

        /// How much heavier each frame is than the one before, on a logarithmic scale. It is the middle one of the slopes
        /// between any two frames, so a single frame can't make one, and counts as much as those slopes agree.
        private var trend: Double {
            let last = Array(logs.suffix(30))
            guard last.count >= 6 else { return 0 }
            var slopes: [Double] = []
            for first in last.indices {
                for second in last.indices.dropFirst(first + 1) {
                    slopes.append((last[second] - last[first]) / Double(second - first))
                }
            }
            slopes.sort()
            let agreement = slopes.count { $0 > 0 } - slopes.count { $0 < 0 }
            return slopes[slopes.count / 2] * Double(abs(agreement)) / Double(slopes.count)
        }
    }
}
