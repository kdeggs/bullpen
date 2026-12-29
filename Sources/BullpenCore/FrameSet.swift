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
            guard let (start, end, step) = Self.plain(piece.utf8) ?? Self.spaced(part) else {
                throw .notAFrame(String(part))
            }
            guard start <= end else { throw .backwards(String(part)) }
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

    /// `7`, `1-240` or `1-100x10` without spaces, which is how lists are written down. They are read with every look at a
    /// job and can have hundreds of thousands of pieces, so this goes through each only once.
    private static func plain(_ text: Substring.UTF8View) -> (start: Int, end: Int, step: Int)? {
        var rest = text[...]
        func take(_ sign: Character) -> Bool {
            guard rest.first == sign.asciiValue else { return false }
            rest.removeFirst()
            return true
        }
        func digits() -> Int? {
            var (number, count) = (0, 0)
            while let sign = rest.first, UInt8(ascii: "0")...UInt8(ascii: "9") ~= sign {
                guard count < 7 else { return nil }
                (number, count) = (number * 10 + Int(sign - UInt8(ascii: "0")), count + 1)
                rest.removeFirst()
            }
            return count > 0 && number <= frameNumberLimit ? number : nil
        }
        func frame() -> Int? { take("-") ? digits().map { -$0 } : digits() }
        guard let start = frame() else { return nil }
        if rest.isEmpty { return (start, start, 1) }
        guard take("-"), let end = frame() else { return nil }
        if rest.isEmpty { return (start, end, 1) }
        guard take("x"), let step = digits(), step > 0, rest.isEmpty else { return nil }
        return (start, end, step)
    }

    /// The same with spaces around the signs. Two numbers with only a space between them aren't a list.
    private static func spaced(_ text: Substring) -> (start: Int, end: Int, step: Int)? {
        guard let match = text.wholeMatch(of: /(-?\d+)\s*(?:-\s*(-?\d+)\s*(?:x\s*(\d+)\s*)?)?/),
            let start = frameNumber(match.1)
        else { return nil }
        guard let endText = match.2 else { return (start, start, 1) }
        guard let end = frameNumber(endText) else { return nil }
        guard let stepText = match.3 else { return (start, end, 1) }
        guard let step = Int(stepText), step > 0 else { return nil }
        return (start, end, step)
    }

    private static func frameNumber(_ text: Substring) -> Int? {
        guard let value = Int(text), abs(value) <= frameNumberLimit else { return nil }
        return value
    }
}

extension FrameSet: CustomStringConvertible {
    /// A short form, such as `1-60,90`. Parsing it gives back the same set.
    public var description: String {
        var parts: [String] = []
        var place = 0
        while place < ranges.count {
            let range = ranges[place]
            let same = evenlySpaced(from: place)
            if same >= Self.fewestWithStep {
                let step = ranges[place + 1].lowerBound - range.lowerBound
                parts.append("\(range.lowerBound)-\(ranges[place + same - 1].lowerBound)x\(step)")
                place += same
            } else {
                parts.append(
                    range.count == 1 ? "\(range.lowerBound)" : "\(range.lowerBound)-\(range.upperBound)")
                place += 1
            }
        }
        return parts.joined(separator: ",")
    }

    /// Fewer single frames are easier to read one by one than as `1-9x2`.
    private static let fewestWithStep = 10

    /// How many single frames from here on have the same gap between them.
    private func evenlySpaced(from place: Int) -> Int {
        guard place + 1 < ranges.count, ranges[place].count == 1, ranges[place + 1].count == 1 else {
            return 1
        }
        let step = ranges[place + 1].lowerBound - ranges[place].lowerBound
        var next = place + 2
        while next < ranges.count, ranges[next].count == 1,
            ranges[next].lowerBound - ranges[next - 1].lowerBound == step
        { next += 1 }
        return next - place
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
