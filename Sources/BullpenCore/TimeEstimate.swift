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
        public var elapsed: Double
        /// How much of it is done, from 0 to 1, if the render program says.
        public var progress: Double?
        public init(elapsed: Double, progress: Double? = nil) {
            self.elapsed = elapsed
            self.progress = progress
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
        let within = left.intersection(FrameSet(ordered[0].number...ordered[ordered.count - 1].number))
        let between = within.frames.compactMap { Self.time(of: $0, between: ordered) }
        let beyond = left.count - between.count
        let recent = Recent(done.map(\.seconds))
        (least, most) = (loading, loading)
        if beyond > 0 {
            let doubt = recent.doubt(ahead: beyond)
            least += Double(beyond) * recent.level * exp(-doubt)
            most += Double(beyond) * recent.level * exp(doubt)
        }
        if !between.isEmpty {
            let (sum, doubt) = (between.reduce(0, +), Self.doubt(of: between.count, between: ordered))
            least += sum * exp(-doubt)
            most += sum * exp(doubt)
        }
        if let current { take(current, usual: recent.level) }
    }

    /// Takes off what the current frame has done, or adds what it needs beyond a usual one.
    private mutating func take(_ current: Current, usual: Double) {
        // The first samples are too few to go by, and include getting the scene ready.
        let whole = current.progress.flatMap { $0 >= 0.2 && $0 <= 1 ? current.elapsed / $0 : nil }
        // A frame that is only a little slower is within the range anyway.
        let extra = max(0, (whole.map { $0 > usual * 1.25 ? $0 : usual } ?? usual) - usual)
        // Without progress, a frame that has used up its time may end at any moment.
        let used = min(current.elapsed, usual + extra)
        least = max(0, least + extra - used)
        most = max(least, most + extra - used)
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
        return limited(
            change / Double(logs.count) + change / 2 / Double(count) + Recent.unknown / Double(logs.count))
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
    fileprivate static func limited(_ variance: Double) -> Double {
        min(0.8, max(0.03, 1.3 * variance.squareRoot()))
    }

    // MARK: Beyond them

    /// What the last frames say about the next ones.
    private struct Recent {
        /// Seconds per frame. Each frame counts half as much as the one 8 after it, so the estimate follows the Mac.
        let level: Double
        private let logs: [Double]
        private let weight: Double

        private static let half = 8.0
        /// A few frames say little about how a shot goes on, however alike they are.
        static let unknown = 0.12 * 0.12

        init(_ times: [Double]) {
            let last = times.suffix(9).sorted()
            let middle = (last[(last.count - 1) / 2] + last[last.count / 2]) / 2
            // One frame that got stuck doesn't make all others slow.
            let capped = times.map { min($0, middle * 2.5) }
            let weights = capped.indices.map { pow(0.5, Double(capped.count - 1 - $0) / Self.half) }
            let sum = weights.reduce(0, +)
            level = zip(weights, capped).reduce(0) { $0 + $1.0 * $1.1 } / sum
            weight = sum * sum / weights.reduce(0) { $0 + $1 * $1 }
            logs = capped.suffix(40).map { log($0) }
        }

        /// Frames differ in two ways. Some differ from their neighbors at random, which evens out over many frames. And
        /// some shots drift, which doesn't: the further ahead, the further off. Comparing frames next to each other with
        /// frames further apart tells one from the other.
        func doubt(ahead: Int) -> Double {
            let apart = min(6, logs.count - 1)
            let near = TimeEstimate.change(logs, apart: 1)
            let drift = max(0, TimeEstimate.change(logs, apart: apart) - near) / Double(max(1, apart - 1))
            let noise = max(0, near - drift) / 2
            let ahead = Double(ahead)
            return TimeEstimate.limited(
                noise / weight + noise / ahead
                    + max(drift, Self.unknown / Double(logs.count)) * (ahead + Self.half) / 3)
        }
    }
}
