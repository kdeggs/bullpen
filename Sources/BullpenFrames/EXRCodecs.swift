/// Unpacks OpenEXR chunks far enough to know that no pixel is missing.
///
/// The layouts are described in the OpenEXR documentation and defined by its reference library.
final class EXRCodecs {
    private let file: FileBytes
    private let inflater: Inflater
    private var packed: [UInt8] = []

    init(file: FileBytes, inflater: Inflater) {
        self.file = file
        self.inflater = inflater
    }

    func check(
        _ range: Range<Int>, _ compression: EXRCheck.Compression, channels: [EXRCheck.Channel],
        box: EXRCheck.Box, expecting expected: Int
    ) throws(Damage) -> FrameFile.Proof {
        switch compression {
        case .none:
            throw .broken("pixels are missing")
        case .zips, .zip:
            try inflater.check(range, of: file, expecting: expected)
            return .checksums
        case .pxr24:
            // Floating point numbers are cut to 24 bits first.
            var bytes = 0
            for channel in channels {
                let (columns, rows) = box.samples(channel)
                bytes += columns * rows * (channel.kind == .float ? 3 : channel.kind.bytes)
            }
            try inflater.check(range, of: file, expecting: bytes)
            return .checksums
        case .rle:
            try file.load(range, into: &packed)
            try Self.checkRuns(packed, expecting: expected)
        case .piz:
            try file.load(range, into: &packed)
            try Self.checkPIZ(packed, expecting: expected / 2)
        case .b44, .b44a:
            try file.load(range, into: &packed)
            try Self.checkBlocks(packed, channels: channels, box: box)
        case .dwaa, .dwab:
            try checkDWA(range)
        case .htj2k256, .htj2k32:
            // The pixels are a JPEG 2000 stream, which always closes with this marker.
            guard try file.bytes(at: range.upperBound - 2, count: 2) == [0xFF, 0xD9] else {
                throw .broken("the end of a chunk is missing")
            }
            _ = try file.isBlank(range)
        }
        return .structure
    }

    /// A count, then either one byte to repeat or that many bytes.
    private static func checkRuns(_ data: [UInt8], expecting expected: Int) throws(Damage) {
        var produced = 0
        var index = 0
        while index < data.count {
            let count = Int(Int8(bitPattern: data[index]))
            index += 1 + (count < 0 ? -count : 1)
            produced += count < 0 ? -count : count + 1
        }
        guard index == data.count, produced == expected else { throw .broken("pixels are missing") }
    }

    /// Blocks of 4 by 4 pixels in 14 bytes, or in 3 where all pixels are the same. Only 16-bit channels are packed.
    private static func checkBlocks(
        _ data: [UInt8], channels: [EXRCheck.Channel], box: EXRCheck.Box
    ) throws(Damage) {
        var index = 0
        for channel in channels {
            let (columns, rows) = box.samples(channel)
            guard channel.kind == .half else {
                index += columns * rows * channel.kind.bytes
                continue
            }
            for _ in 0..<(dividedUp(columns, by: 4) * dividedUp(rows, by: 4)) {
                guard index + 3 <= data.count else { throw .broken("pixels are missing") }
                let isFlat = data[index + 2] >= 13 << 2
                // Black isn't stored as zeros. Zeros would be a number that no renderer writes.
                if !isFlat, index + 14 <= data.count, (index..<index + 14).allSatisfy({ data[$0] == 0 }) {
                    throw .broken("a block of pixels is blank")
                }
                index += isFlat ? 3 : 14
            }
        }
        guard index == data.count else { throw .broken("pixels are missing") }
    }

    /// A map of the values in use, then all values as Huffman codes.
    private static func checkPIZ(_ data: [UInt8], expecting expected: Int) throws(Damage) {
        guard data.count >= 4 else { throw .broken("pixels are missing") }
        let first = Int(data[0]) | Int(data[1]) << 8
        let last = Int(data[2]) | Int(data[3]) << 8
        let codes = 4 + (first <= last ? last - first + 1 : 0) + 4
        guard last < 8192, data.count >= codes else { throw .broken("compressed pixels are wrong") }
        guard number(data, at: codes - 4) == data.count - codes else { throw .broken("pixels are missing") }
        try checkHuffman(data, from: codes, expecting: expected)
    }

    private static func number(_ data: [UInt8], at index: Int) -> Int {
        (0..<4).reduce(0) { $0 | Int(data[index + $1]) << (8 * $1) }
    }

    /// Follows Huffman codes to the last one. Which value a code stands for doesn't matter, only how many there are.
    static func checkHuffman(
        _ data: [UInt8], from start: Int = 0, expecting expected: Int
    ) throws(Damage) {
        if data.count == start, expected == 0 { return }
        let wrong = Damage.broken("compressed pixels are wrong")
        guard data.count - start >= 20 else { throw .broken("pixels are missing") }
        let first = number(data, at: start)
        let last = number(data, at: start + 4)
        let bitCount = number(data, at: start + 12)
        guard first <= last, last <= 65536 else { throw wrong }

        // The length of each code, 6 bits each. The highest values stand for a run of unused codes.
        var bits = Bits(at: start + 20)
        var lastLength = 0
        var counts = [Int](repeating: 0, count: 64)
        var symbol = first
        while symbol <= last {
            let length = bits.take(6, from: data)
            switch length {
            case 63: symbol += bits.take(8, from: data) + 6
            case 59...62: symbol += length - 59 + 2
            default:
                counts[length] += 1
                if symbol == last { lastLength = length }
                symbol += 1
            }
        }
        // The last symbol repeats the one before it. It always has a code.
        guard symbol == last + 1, lastLength > 0, bits.isInside(data) else { throw wrong }

        // Longer codes start lower, and codes of one length follow each other.
        var starts = [Int](repeating: 0, count: 64)
        var code = 0
        for length in stride(from: 58, through: 1, by: -1) {
            starts[length] = code
            guard code + counts[length] <= 1 << length else { throw wrong }
            code = (code + counts[length]) >> 1
        }
        func length(of value: Int, bits width: Int, from shortest: Int) -> Int {
            for length in shortest..<max(shortest, width + 1) where counts[length] > 0 {
                let prefix = value >> (width - length)
                if prefix >= starts[length], prefix < starts[length] + counts[length] { return length }
            }
            return 0
        }
        let short = 12
        let quick = (0..<(1 << short)).map { UInt8(length(of: $0, bits: short, from: 1)) }
        let repeatCode = starts[lastLength] + counts[lastLength] - 1

        var codes = Bits(at: bits.nextByte)
        guard (bitCount + 7) / 8 <= data.count - codes.index else { throw .broken("pixels are missing") }
        var left = bitCount
        var produced = 0
        // How often the same code has come up in a row. Zeros that replaced pixels read as one code over and over.
        var latest = (width: 0, value: 0, count: 0)
        while left > 0 {
            codes.fill(from: data)
            var width = Int(quick[codes.peek(short)])
            if width == 0 { width = length(of: codes.peek(56), bits: 56, from: short + 1) }
            guard width > 0, width <= left else { throw wrong }
            let value = codes.take(width, from: data)
            left -= width
            if width == lastLength, value == repeatCode {
                guard left >= 8, produced > 0 else { throw wrong }
                produced += codes.take(8, from: data)
                left -= 8
                latest.count = 0
            } else {
                produced += 1
                latest = (width, value, latest.width == width && latest.value == value ? latest.count + 1 : 1)
                // Writers use the repeat code as soon as it is shorter.
                guard width * (latest.count - 1) <= width + lastLength + 8 else {
                    throw .broken("a part of the compressed pixels is blank")
                }
            }
            guard produced <= expected else { throw .broken("it holds more pixels than its size") }
        }
        guard produced == expected else { throw .broken("pixels are missing") }
    }

    /// Up to 56 bits at a time, highest first. Past the end it gives zeros, and `isInside` tells.
    private struct Bits {
        private(set) var index: Int
        private var held: UInt64 = 0
        private var count = 0

        init(at index: Int) { self.index = index }

        /// The first whole byte that nothing was taken from.
        var nextByte: Int { index - count / 8 }
        func isInside(_ data: [UInt8]) -> Bool { nextByte <= data.count }

        mutating func fill(from data: [UInt8]) {
            while count <= 56 {
                held = held << 8 | UInt64(index < data.count ? data[index] : 0)
                index += 1
                count += 8
            }
        }

        func peek(_ width: Int) -> Int { Int((held >> UInt64(count - width)) & ((1 << UInt64(width)) - 1)) }

        mutating func take(_ width: Int, from data: [UInt8]) -> Int {
            if count < width { fill(from: data) }
            defer { count -= width }
            return peek(width)
        }
    }

    /// Up to four packed sections, after a header with their sizes.
    private func checkDWA(_ range: Range<Int>) throws(Damage) {
        var cursor = Cursor(file, at: range.lowerBound, bigEndian: false)
        guard range.count >= 88 else { throw .broken("pixels are missing") }
        var numbers: [Int] = []
        for _ in 0..<11 { numbers.append(try cursor.length(UInt64.self)) }
        let version = numbers[0]
        guard version <= 2 else { throw .broken("this version of OpenEXR compression is unknown") }
        if version == 2 {
            // A list of rules for the channels. Its size includes the two bytes of the size.
            let length = try cursor.length(UInt16.self)
            guard length >= 2 else { throw .broken("compressed pixels are wrong") }
            try cursor.skip(length - 2)
        }

        let (other, detail, base, runs) = (numbers[2], numbers[3], numbers[4], numbers[5])
        var offset = cursor.offset
        var sections: [Range<Int>] = []
        for length in [other, detail, base, runs] {
            let section = try file.range(at: offset, count: length)
            sections.append(section)
            offset = section.upperBound
        }
        // The reference library leaves one unused byte at the end of some chunks.
        guard offset > cursor.offset, range.upperBound - offset <= 8 else {
            throw .broken("pixels are missing")
        }

        for (section, count) in zip(
            [sections[0], sections[2], sections[3]], [numbers[1], try product(numbers[9], 2), numbers[6]])
        where !section.isEmpty || count > 0 {
            try inflater.check(section, of: file, expecting: count)
        }
        let detailCount = numbers[8]
        if numbers[10] == 0 {
            try file.load(sections[1], into: &packed)
            try Self.checkHuffman(packed, expecting: detailCount)
        } else if !sections[1].isEmpty || detailCount > 0 {
            try inflater.check(sections[1], of: file, expecting: try product(detailCount, 2))
        }
    }
}
