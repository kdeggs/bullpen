/// A set of frame numbers, written the way people type them: `1-240`, `1,60,120` or `1-100x10`.
///
/// Stored as sorted ranges, so a set of a million frames costs no more than a set of ten.
public struct FrameSet: Hashable, Sendable {
    /// Sorted, never overlapping and never touching.
    public private(set) var ranges: [ClosedRange<Int>] = []

    public init() {}

    public init(_ range: ClosedRange<Int>) {
        ranges = [range]
    }

    public init(_ frames: some Sequence<Int>) {
        self.init(ranges: frames.map { $0...$0 })
    }

    public init(ranges unordered: [ClosedRange<Int>]) {
        for range in unordered.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = ranges.last, range.lowerBound - 1 <= last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                ranges.append(range)
            }
        }
    }

    public var isEmpty: Bool { ranges.isEmpty }
    public var count: Int { ranges.reduce(0) { $0 + $1.count } }
    public var first: Int? { ranges.first?.lowerBound }
    public var last: Int? { ranges.last?.upperBound }

    /// Every frame, lowest first.
    public var frames: some Sequence<Int> { ranges.lazy.flatMap { $0 } }

    public func contains(_ frame: Int) -> Bool {
        var low = 0
        var high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].upperBound < frame { low = middle + 1 } else { high = middle }
        }
        return low < ranges.count && ranges[low].contains(frame)
    }

    public func union(_ other: FrameSet) -> FrameSet {
        FrameSet(ranges: ranges + other.ranges)
    }

    public func intersection(_ other: FrameSet) -> FrameSet {
        subtracting(subtracting(other))
    }

    public func subtracting(_ other: FrameSet) -> FrameSet {
        var result: [ClosedRange<Int>] = []
        var index = 0
        for range in ranges {
            var start = range.lowerBound
            while index < other.ranges.count, other.ranges[index].upperBound < start { index += 1 }
            var probe = index
            while probe < other.ranges.count, other.ranges[probe].lowerBound <= range.upperBound {
                let hole = other.ranges[probe]
                if hole.lowerBound > start { result.append(start...(hole.lowerBound - 1)) }
                start = max(start, hole.upperBound + 1)
                probe += 1
            }
            if start <= range.upperBound { result.append(start...range.upperBound) }
        }
        return FrameSet(ranges: result)
    }

    public mutating func insert(_ frame: Int) {
        self = union(FrameSet(frame...frame))
    }
}

extension FrameSet {
    public enum ParseError: Error, Equatable, Sendable {
        case empty
        case notAFrame(String)
        case backwards(String)
        case tooManyFrames(limit: Int)
    }

    /// The most frames one job may ask for. High enough for a feature, low enough to catch a typo.
    public static let frameLimit = 1_000_000

    /// The largest frame number either way, which is also the largest Blender accepts.
    public static let frameNumberLimit = 1_048_574

    public init(parsing text: String) throws(ParseError) {
        var found: [ClosedRange<Int>] = []
        var total = 0
        for piece in text.split(separator: ",", omittingEmptySubsequences: false) {
            let part = piece.trimmingPrefix(while: \.isWhitespace)
            if part.isEmpty {
                throw text.allSatisfy({ $0.isWhitespace || $0 == "," }) ? .empty : .notAFrame(String(piece))
            }
            // Spaces may stand around a sign, but two numbers with only a space between them aren't one.
            guard let match = part.wholeMatch(of: /(-?\d+)\s*(?:-\s*(-?\d+)\s*(?:x\s*(\d+)\s*)?)?/),
                let start = Self.frameNumber(match.1)
            else { throw .notAFrame(String(part)) }
            guard let endText = match.2 else {
                found.append(start...start)
                total += 1
                continue
            }
            guard let end = Self.frameNumber(endText) else { throw .notAFrame(String(part)) }
            guard start <= end else { throw .backwards(String(part)) }
            var step = 1
            if let stepText = match.3 {
                guard let value = Int(stepText), value > 0 else { throw .notAFrame(String(part)) }
                step = value
            }
            total += (end - start) / step + 1
            guard total <= Self.frameLimit else { throw .tooManyFrames(limit: Self.frameLimit) }
            if step == 1 {
                found.append(start...end)
            } else {
                found += stride(from: start, through: end, by: step).map { $0...$0 }
            }
        }
        guard total <= Self.frameLimit else { throw .tooManyFrames(limit: Self.frameLimit) }
        self.init(ranges: found)
    }

    private static func frameNumber(_ text: Substring) -> Int? {
        guard let value = Int(text), abs(value) <= frameNumberLimit else { return nil }
        return value
    }
}

extension FrameSet: CustomStringConvertible {
    /// The shortest plain form, such as `1-60,90`. Parsing it gives back the same set.
    public var description: String {
        ranges.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)" }
            .joined(separator: ",")
    }
}

extension FrameSet: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        if text.isEmpty {
            self.init()
            return
        }
        do {
            try self.init(parsing: text)
        } catch {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Not a frame list: \(text)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
