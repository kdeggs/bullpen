import Foundation

/// What a frame looks like, small enough to keep one for every frame.
public struct FrameLook: Codable, Hashable, Sendable {
    /// Nothing to see in the whole picture.
    public enum Flat: String, Codable, Hashable, Sendable {
        case transparent
        case oneColor = "one_color"
    }
    /// Of the small picture.
    public static let columns = 32
    public static let rows = 18

    public var width: Int
    public var height: Int
    public var flat: Flat?
    /// From 0 for black to 1 for white, the way a screen shows it.
    public var brightness: Double
    /// The whole picture in 32 by 18 points, three bytes each.
    public var small: Data

    public init(width: Int, height: Int, flat: Flat?, brightness: Double, small: Data) {
        self.width = width
        self.height = height
        self.flat = flat
        self.brightness = brightness
        self.small = small
    }

    /// How different two pictures are, from 0 for the same to 1 for black and white.
    public func change(from other: FrameLook) -> Double {
        guard small.count == other.small.count, !small.isEmpty else { return 0 }
        var sum = 0
        for (one, two) in zip(small, other.small) { sum += abs(Int(one) - Int(two)) }
        return Double(sum) / Double(small.count) / 255
    }
}

/// Something about a frame that somebody should look at. Whether it is wrong is for them to say.
public struct FrameFlag: Codable, Hashable, Sendable {
    /// New kinds may appear within version 1.
    public struct Kind: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let damaged = Kind(rawValue: "damaged")
        public static let wrongSize = Kind(rawValue: "wrong_size")
        public static let transparent = Kind(rawValue: "transparent")
        public static let oneColor = Kind(rawValue: "one_color")
        /// Unlike both of its neighbors, which look alike.
        public static let jump = Kind(rawValue: "jump")
        public static let gpuReset = Kind(rawValue: "gpu_reset")
        public static let olderScene = Kind(rawValue: "older_scene")
        public static let slow = Kind(rawValue: "slow")
    }
    public var kind: Kind
    /// Such as "1:41, adjacent frames 1:12".
    public var detail: String?
    public init(_ kind: Kind, _ detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }

    /// In one word where that is enough, for a label on a small picture.
    public var short: String {
        switch kind {
        case .damaged: "Damaged"
        case .oneColor: "Solid"
        case .jump: "Jump"
        case .gpuReset: "GPU reset"
        case .olderScene: "Older scene"
        default: title
        }
    }

    /// In a few words, for a list.
    public var title: String {
        switch kind {
        case .damaged: "Damaged file"
        case .wrongSize: "Wrong size"
        case .transparent: "Empty"
        case .oneColor: "One solid color"
        case .jump: "Sudden jump"
        case .gpuReset: "GPU reset while rendering"
        case .olderScene: "From an older scene"
        case .slow: "Slow"
        default: kind.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

/// Finds frames that somebody should look at, by comparing each with what is expected and with its neighbors.
public enum FrameChecks {
    /// What is known about one frame.
    public struct Facts: Hashable, Sendable {
        public var frame: Int
        public var seconds: Double?
        public var look: FrameLook?
        /// Why its file can't be read in full.
        public var damage: String?
        public var wasReset: Bool
        public var isOlder: Bool
        /// The first one after the program was opened, which also takes the time to prepare the scene.
        public var isFirst: Bool
        public init(
            frame: Int, seconds: Double? = nil, look: FrameLook? = nil, damage: String? = nil,
            wasReset: Bool = false, isOlder: Bool = false, isFirst: Bool = false
        ) {
            self.isFirst = isFirst
            self.frame = frame
            self.seconds = seconds
            self.look = look
            self.damage = damage
            self.wasReset = wasReset
            self.isOlder = isOlder
        }
    }

    /// - Parameters:
    ///   - frames: In the order of their numbers.
    ///   - size: What the scene says. Without it, the size that most frames have.
    public static func flags(
        _ frames: [Facts], size: (width: Int, height: Int)? = nil
    ) -> [Int: [FrameFlag]] {
        var flags: [Int: [FrameFlag]] = [:]
        let expected = size ?? usualSize(frames)
        let changes = changes(frames)
        for (index, one) in frames.enumerated() {
            var found: [FrameFlag] = []
            if let damage = one.damage { found.append(.init(.damaged, damage)) }
            if let look = one.look {
                if let expected, (look.width, look.height) != expected {
                    found.append(
                        .init(
                            .wrongSize,
                            "\(look.width) × \(look.height) instead of \(expected.width) × \(expected.height)"
                        ))
                }
                switch look.flat {
                case let flat? where !isFade(at: index, frames, changes):
                    found.append(.init(flat == .transparent ? .transparent : .oneColor))
                case _?: break
                case nil: if isJump(at: index, frames, changes) { found.append(.init(.jump)) }
                }
            }
            if one.wasReset { found.append(.init(.gpuReset)) }
            if one.isOlder { found.append(.init(.olderScene)) }
            if !one.isFirst, let usual = slowBeside(index, frames), let seconds = one.seconds {
                found.append(.init(.slow, "\(Words.clock(seconds)), adjacent frames \(Words.clock(usual))"))
            }
            if !found.isEmpty { flags[one.frame] = found }
        }
        return flags
    }

    /// Checks that couldn't be made, for want of something to compare with. Nobody can say that a frame passed them.
    public static func notMade(
        _ frames: [Facts], size: (width: Int, height: Int)? = nil
    ) -> [Int: [FrameFlag.Kind]] {
        let hasSize = (size ?? usualSize(frames)) != nil
        let changes = changes(frames)
        var all: [Int: [FrameFlag.Kind]] = [:]
        for (index, one) in frames.enumerated() {
            var kinds: [FrameFlag.Kind] = []
            if one.look == nil { kinds += [.oneColor] }
            if one.look == nil || !hasSize { kinds.append(.wrongSize) }
            if changes[index] == nil || index + 1 >= frames.count || changes[index + 1] == nil {
                kinds.append(.jump)
            }
            if one.isFirst || one.seconds == nil || timesBeside(index, frames).count < leastTimes {
                kinds.append(.slow)
            }
            if !kinds.isEmpty { all[one.frame] = kinds }
        }
        return all
    }

    private static func usualSize(_ frames: [Facts]) -> (width: Int, height: Int)? {
        var counts: [[Int]: Int] = [:]
        for look in frames.compactMap(\.look) { counts[[look.width, look.height], default: 0] += 1 }
        // Of two sizes that are as common, neither is wrong.
        let sorted = counts.sorted { $0.value > $1.value }
        guard let first = sorted.first, sorted.count == 1 || first.value > sorted[1].value else { return nil }
        return (first.key[0], first.key[1])
    }

    // MARK: Jumps

    /// How much each frame differs from the one right before it. `nil` without both.
    public static func changes(_ frames: [Facts]) -> [Double?] {
        frames.indices.map { index in
            guard index > 0, frames[index - 1].frame == frames[index].frame - 1,
                let look = frames[index].look,
                let before = frames[index - 1].look
            else { return nil }
            return look.change(from: before)
        }
    }

    /// A cut or a fast move changes the picture and stays changed. One or two frames that differ from both sides, while
    /// these look alike, are something else. Two, because animation often holds each picture for two frames.
    private static func isJump(at index: Int, _ frames: [Facts], _ changes: [Double?]) -> Bool {
        [index...index, index - 1...index, index...index + 1].contains { stands($0, apart: frames, changes) }
    }

    private static func stands(_ run: ClosedRange<Int>, apart frames: [Facts], _ changes: [Double?]) -> Bool {
        guard run.lowerBound > 0, run.upperBound + 1 < frames.count,
            (run.lowerBound...run.upperBound + 1).allSatisfy({ changes[$0] != nil }),
            let before = frames[run.lowerBound - 1].look, let after = frames[run.upperBound + 1].look
        else { return false }
        let least = run.compactMap { frames[$0].look }.reduce(1.0) {
            min($0, $1.change(from: before), $1.change(from: after))
        }
        guard least > 0.03, after.change(from: before) < 0.4 * least else { return false }
        // In a shot that flickers all the time, one more flicker is nothing. On twos and threes, many frames are the same
        // as the one before, and only the others say how much is usual.
        let near = (max(1, run.lowerBound - 10)...min(frames.count - 1, run.upperBound + 11)).filter {
            $0 < run.lowerBound || $0 > run.upperBound + 1
        }
        let steps = near.compactMap { changes[$0] }
        let moving = steps.filter { $0 > 0.003 }
        return least > 5 * (middle(moving.count >= 5 ? moving : steps) ?? 0)
    }

    /// Black at the end of a fade is meant to be there, and so is an overlay before its first picture comes in.
    ///
    /// In a fade, the frames beside it move away from it step by step, however fast. Beside a frame that went wrong, they
    /// are all about as far away.
    private static func isFade(at index: Int, _ frames: [Facts], _ changes: [Double?]) -> Bool {
        guard let flat = frames[index].look else { return false }
        var (first, last) = (index, index)
        while first > 0, changes[first] != nil, frames[first - 1].look?.flat != nil { first -= 1 }
        while last + 1 < frames.count, changes[last + 1] != nil, frames[last + 1].look?.flat != nil {
            last += 1
        }
        // An overlay can appear or go at once. Nothing at all in the whole sequence is another matter.
        let isAtEnd = first == 0 || last == frames.count - 1
        if flat.flat == .transparent, isAtEnd, last - first >= 2, last - first < frames.count - 1 {
            return true
        }
        func leads(_ step: Int) -> Bool {
            var distances: [Double] = []
            var place = step < 0 ? first - 1 : last + 1
            while distances.count < 5, frames.indices.contains(place),
                changes[step < 0 ? place + 1 : place] != nil,
                let look = frames[place].look
            {
                distances.append(look.change(from: flat))
                place += step
            }
            guard distances.count >= 2, zip(distances, distances.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                return false
            }
            return distances.last! > max(1.4 * distances[0], 0.001)
        }
        return leads(-1) || leads(1)
    }

    // MARK: Time

    /// What the frames around a slow one took. `nil` if it isn't slow, or if there are too few to tell.
    private static func slowBeside(_ index: Int, _ frames: [Facts]) -> Double? {
        guard let seconds = frames[index].seconds else { return nil }
        let times = timesBeside(index, frames)
        guard times.count >= leastTimes, let usual = middle(times) else { return nil }
        let spread = middle(times.map { abs($0 - usual) }) ?? 0
        return seconds > usual + max(0.35 * usual, 6 * spread, 3) ? usual : nil
    }

    private static let leastTimes = 4
    private static func timesBeside(_ index: Int, _ frames: [Facts]) -> [Double] {
        (max(0, index - 6)...min(frames.count - 1, index + 6)).filter { $0 != index }.compactMap {
            frames[$0].seconds
        }
    }

    private static func middle(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.sorted()[values.count / 2]
    }
}
