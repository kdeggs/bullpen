import Foundation

/// Writes OpenEXR files in every layout and compression the check knows, so that no file from elsewhere is needed.
struct EXRWriter {
    struct Channel {
        var name: String
        /// 0 is a whole number, 1 is 16-bit and 2 is 32-bit floating point.
        var kind: Int32 = 1
        var step = 1
        var bytes: Int { kind == 1 ? 2 : 4 }
    }

    var width = 23
    var height = 41
    /// Files may count pixels from anywhere.
    var origin = (x: 0, y: 0)
    var channels = [Channel(name: "B"), Channel(name: "G"), Channel(name: "R")]
    var compression: UInt8 = 0
    /// The size of the tiles, and whether smaller copies follow: 0 for none, 1 for both directions, 2 for each.
    var tile: (width: Int, height: Int, mode: UInt8)?
    var parts = 1
    var isDeep = false
    var isBlack = false

    private var lines: Int { [1, 1, 1, 16, 32, 16, 32, 32, 32, 256][Int(compression)] }

    /// Few different values, all between 0.5 and 2.
    private func sample(_ channel: Int, _ x: Int, _ y: Int) -> UInt16 {
        isBlack ? 0 : 0x3800 + UInt16((x / 4 * 3 + y / 4 * 5 + channel * 7) % 40) * 32
    }

    private typealias Box = (x: Range<Int>, y: Range<Int>)

    private func columns(_ channel: Channel, _ box: Box) -> [Int] {
        box.x.filter { ($0 + origin.x) % channel.step == 0 }
    }
    private func rows(_ channel: Channel, _ box: Box) -> [Int] {
        box.y.filter { ($0 + origin.y) % channel.step == 0 }
    }

    private func bytes(_ index: Int, _ x: Int, _ y: Int) -> [UInt8] {
        let value = sample(index, x, y)
        var bytes = Bytes()
        switch channels[index].kind {
        case 1: bytes.add(value)
        case 2: bytes.add(Float(Float16(bitPattern: value)).bitPattern)
        default: bytes.add(UInt32(value))
        }
        return Array(bytes.data)
    }

    /// The pixels as an uncompressed chunk has them: line by line, and in each line channel by channel.
    private func raw(_ box: Box) -> [UInt8] {
        box.y.flatMap { y in
            channels.indices.filter { (y + origin.y) % channels[$0].step == 0 }.flatMap { index in
                columns(channels[index], box).flatMap { bytes(index, $0, y) }
            }
        }
    }

    /// The same pixels, one whole channel after the other.
    private func planes(_ box: Box) -> [[UInt8]] {
        channels.indices.map { index in
            rows(channels[index], box).flatMap { y in
                columns(channels[index], box).flatMap { bytes(index, $0, y) }
            }
        }
    }

    // MARK: File

    func data() -> Data {
        var file = Bytes()
        file.add([0x76, 0x2F, 0x31, 0x01])
        let isMultiPart = parts > 1
        file.add(
            UInt32(
                2 | (tile != nil && !isMultiPart && !isDeep ? 0x200 : 0) | (isDeep ? 0x800 : 0)
                    | (isMultiPart ? 0x1000 : 0)))
        let chunks = chunks()
        for part in 0..<parts { addHeader(to: &file, part: part, chunkCount: chunks.count) }
        if isMultiPart { file.add(UInt8(0)) }

        let tables = file.data.count
        file.add([UInt8](repeating: 0, count: parts * chunks.count * 8))
        for part in 0..<parts {
            for (index, chunk) in chunks.enumerated() {
                file.set(UInt64(file.data.count), at: tables + (part * chunks.count + index) * 8)
                if isMultiPart { file.add(Int32(part)) }
                file.add(chunk)
            }
        }
        return file.data
    }

    private func addHeader(to file: inout Bytes, part: Int, chunkCount: Int) {
        func attribute(_ name: String, _ type: String, _ build: (inout Bytes) -> Void) {
            var value = Bytes()
            build(&value)
            file.add(name)
            file.add(type)
            file.add(Int32(value.data.count))
            file.add(value.data)
        }
        attribute("channels", "chlist") { value in
            for channel in channels {
                value.add(channel.name)
                value.add(channel.kind)
                value.add(UInt32(0))
                value.add(Int32(channel.step))
                value.add(Int32(channel.step))
            }
            value.add(UInt8(0))
        }
        attribute("compression", "compression") { $0.add(compression) }
        for name in ["dataWindow", "displayWindow"] {
            attribute(name, "box2i") {
                for edge in [origin.x, origin.y, origin.x + width - 1, origin.y + height - 1] {
                    $0.add(Int32(edge))
                }
            }
        }
        attribute("lineOrder", "lineOrder") { $0.add(UInt8(0)) }
        attribute("pixelAspectRatio", "float") { $0.add(Float(1).bitPattern) }
        attribute("screenWindowCenter", "v2f") { $0.add(UInt64(0)) }
        attribute("screenWindowWidth", "float") { $0.add(Float(1).bitPattern) }
        if let tile {
            attribute("tiles", "tiledesc") {
                $0.add(UInt32(tile.width))
                $0.add(UInt32(tile.height))
                $0.add(tile.mode)
            }
        }
        if parts > 1 || isDeep {
            let type =
                isDeep
                ? (tile == nil ? "deepscanline" : "deeptile") : tile == nil ? "scanlineimage" : "tiledimage"
            attribute("name", "string") { $0.add(Array("part\(part)".utf8)) }
            attribute("type", "string") { $0.add(Array(type.utf8)) }
            attribute("chunkCount", "int") { $0.add(Int32(chunkCount)) }
            if isDeep { attribute("version", "int") { $0.add(Int32(1)) } }
        }
        file.add(UInt8(0))
    }

    private func chunks() -> [Data] {
        guard let tile else {
            return stride(from: 0, to: height, by: lines).map { top in
                chunk([top + origin.y], (0..<width, top..<min(height, top + lines)))
            }
        }
        func levels(_ size: Int) -> Int { Int(log2(Double(size))) + 1 }
        var pairs = [(0, 0)]
        if tile.mode == 1 { pairs = (0..<levels(max(width, height))).map { ($0, $0) } }
        if tile.mode == 2 {
            pairs = (0..<levels(height)).flatMap { y in (0..<levels(width)).map { ($0, y) } }
        }
        return pairs.flatMap { levelX, levelY in
            let (levelWidth, levelHeight) = (max(1, width >> levelX), max(1, height >> levelY))
            return stride(from: 0, to: levelHeight, by: tile.height).flatMap { top in
                stride(from: 0, to: levelWidth, by: tile.width).map { left in
                    chunk(
                        [left / tile.width, top / tile.height, levelX, levelY],
                        (left..<min(levelWidth, left + tile.width), top..<min(levelHeight, top + tile.height))
                    )
                }
            }
        }
    }

    private func chunk(_ place: [Int], _ box: Box) -> Data {
        var chunk = Bytes()
        for number in place { chunk.add(Int32(number)) }
        if isDeep {
            // One sample in every pixel. The table holds running totals for each line.
            var table = Bytes()
            for _ in box.y { for count in 1...box.x.count { table.add(Int32(count)) } }
            let samples = raw(box)
            let packed = (packDeep(Array(table.data)), packDeep(samples))
            chunk.add(UInt64(packed.0.count))
            chunk.add(UInt64(packed.1.count))
            chunk.add(UInt64(samples.count))
            chunk.add(packed.0)
            chunk.add(packed.1)
        } else {
            let raw = raw(box)
            let packed = pack(raw, box)
            let stored = packed.count < raw.count ? packed : raw
            chunk.add(Int32(stored.count))
            chunk.add(stored)
        }
        return chunk.data
    }

    // MARK: Compression

    private func packDeep(_ raw: [UInt8]) -> [UInt8] {
        let packed =
            compression == 0
            ? raw : compression == 1 ? Self.runs(Self.shuffled(raw)) : zlibPacked(Self.shuffled(raw))
        return packed.count < raw.count ? packed : raw
    }

    private func pack(_ raw: [UInt8], _ box: Box) -> [UInt8] {
        switch compression {
        case 1: Self.runs(Self.shuffled(raw))
        case 2, 3: zlibPacked(Self.shuffled(raw))
        case 4: piz(box)
        case 5: pxr24(box)
        case 6, 7: blocks(box)
        case 8, 9: dwa(box)
        default: raw
        }
    }

    /// Even bytes first, then odd ones, each stored as the difference to the one before.
    private static func shuffled(_ raw: [UInt8]) -> [UInt8] {
        let split =
            stride(from: 0, to: raw.count, by: 2).map { raw[$0] }
            + stride(from: 1, to: raw.count, by: 2).map { raw[$0] }
        return split.indices.map { $0 == 0 ? split[0] : split[$0] &- split[$0 - 1] &+ 128 }
    }

    private static func runs(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var literal: [UInt8] = []
        func flush() {
            if !literal.isEmpty { result += [UInt8(bitPattern: Int8(-literal.count))] + literal }
            literal = []
        }
        var index = 0
        while index < bytes.count {
            let run = bytes[index...].prefix(128).prefix { $0 == bytes[index] }.count
            if run >= 3 {
                flush()
                result += [UInt8(run - 1), bytes[index]]
                index += run
            } else {
                literal.append(bytes[index])
                index += 1
                if literal.count == 127 { flush() }
            }
        }
        flush()
        return result
    }

    private func pxr24(_ box: Box) -> [UInt8] {
        var result: [UInt8] = []
        for y in box.y {
            for index in channels.indices where (y + origin.y) % channels[index].step == 0 {
                var previous: UInt32 = 0
                let values = columns(channels[index], box).map { x -> UInt32 in
                    let bytes = bytes(index, x, y)
                    let value = bytes.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                    let kept = channels[index].kind == 2 ? value >> 8 : value
                    defer { previous = kept }
                    return kept &- previous
                }
                let width = channels[index].kind == 2 ? 3 : channels[index].bytes
                for byte in stride(from: width - 1, through: 0, by: -1) {
                    result += values.map { UInt8(truncatingIfNeeded: $0 >> UInt32(8 * byte)) }
                }
            }
        }
        return zlibPacked(result)
    }

    /// Only right for pixels that are the same in each block of 4 by 4.
    private func blocks(_ box: Box) -> [UInt8] {
        channels.indices.flatMap { index -> [UInt8] in
            stride(from: box.y.lowerBound, to: box.y.upperBound, by: 4).flatMap { y in
                stride(from: box.x.lowerBound, to: box.x.upperBound, by: 4).flatMap { x -> [UInt8] in
                    let value = sample(index, x, y) | 0x8000
                    let start = [UInt8(value >> 8), UInt8(value & 0xFF)]
                    if compression == 7 { return start + [0xFC] }
                    var bits = BitWriter()
                    bits.add(0, 6)
                    for _ in 0..<15 { bits.add(0x20, 6) }
                    return start + bits.bytes
                }
            }
        }
    }

    /// Pixels that aren't color, which this compression keeps exactly.
    private func dwa(_ box: Box) -> [UInt8] {
        let plain = planes(box).flatMap { $0 }
        let packed = zlibPacked(plain)
        return Self.dwaChunk(other: (packed, plain.count), detail: ([], 0), base: ([], 0), runs: ([], 0))
    }

    static func dwaChunk(
        other: ([UInt8], count: Int), detail: ([UInt8], count: Int), base: ([UInt8], count: Int),
        runs: ([UInt8], count: Int)
    ) -> [UInt8] {
        var chunk = Bytes()
        for number in [
            2, other.count, other.0.count, detail.0.count, base.0.count, runs.0.count, runs.count, runs.count,
            detail.count, base.count, 0,
        ] { chunk.add(UInt64(number)) }
        chunk.add(UInt16(2))
        for section in [other.0, detail.0, base.0, runs.0] { chunk.add(section) }
        return Array(chunk.data)
    }

    /// Only right for chunks one pixel wide or high, where the wavelet step of this compression changes nothing.
    private func piz(_ box: Box) -> [UInt8] {
        let plain = planes(box).flatMap { $0 }
        let values = stride(from: 0, to: plain.count, by: 2).map { Int(plain[$0]) | Int(plain[$0 + 1]) << 8 }
        // Zero is always taken to be in use and isn't marked.
        let used = Set(values).subtracting([0]).sorted()
        var ranks = [0: 0]
        for (index, value) in used.enumerated() { ranks[value] = index + 1 }
        var map = [UInt8](repeating: 0, count: 8192)
        for value in used { map[value / 8] |= 1 << UInt8(value % 8) }
        let first = map.firstIndex { $0 != 0 } ?? 8191
        let last = map.lastIndex { $0 != 0 } ?? 0
        let codes = Self.huffman(values.map { ranks[$0]! })
        var chunk = Bytes()
        chunk.add(UInt16(first))
        chunk.add(UInt16(last))
        if first <= last { chunk.add(map[first...last]) }
        chunk.add(Int32(codes.count))
        chunk.add(codes)
        return Array(chunk.data)
    }

    static func huffman(_ values: [Int]) -> [UInt8] {
        let first = values.min()!
        let last = values.max()! + 1
        // Join the two rarest groups until one is left. Every join makes the codes in both one bit longer.
        var groups = Dictionary(grouping: values) { $0 }.map { (count: $0.value.count, symbols: [$0.key]) }
        groups.append((1, [last]))
        var lengths: [Int: Int] = [:]
        while groups.count > 1 {
            groups.sort { ($0.count, $0.symbols[0]) > ($1.count, $1.symbols[0]) }
            let (one, two) = (groups.removeLast(), groups.removeLast())
            for symbol in one.symbols + two.symbols { lengths[symbol, default: 0] += 1 }
            groups.append((one.count + two.count, one.symbols + two.symbols))
        }
        var codes: [Int: Int] = [:]
        var code = 0
        for length in stride(from: 58, through: 1, by: -1) {
            let symbols = lengths.filter { $0.value == length }.keys.sorted()
            for (index, symbol) in symbols.enumerated() { codes[symbol] = code + index }
            code = (code + symbols.count) >> 1
        }

        var table = BitWriter()
        var symbol = first
        while symbol <= last {
            if let length = lengths[symbol] {
                table.add(length, 6)
                symbol += 1
                continue
            }
            var run = 0
            while run < 261, symbol + run <= last, lengths[symbol + run] == nil { run += 1 }
            switch run {
            case 1: table.add(0, 6)
            case 2...5: table.add(59 + run - 2, 6)
            default:
                table.add(63, 6)
                table.add(run - 6, 8)
            }
            symbol += run
        }

        var data = BitWriter()
        var index = 0
        while index < values.count {
            let value = values[index]
            let run = values[index...].prefix(256).prefix { $0 == value }.count
            let (width, repeatWidth) = (lengths[value]!, lengths[last]!)
            if width + repeatWidth + 8 < width * (run - 1) {
                data.add(codes[value]!, width)
                data.add(codes[last]!, repeatWidth)
                data.add(run - 1, 8)
            } else {
                for _ in 0..<run { data.add(codes[value]!, width) }
            }
            index += run
        }
        var result = Bytes()
        for number in [first, last, table.bytes.count, data.count, 0] { result.add(UInt32(number)) }
        result.add(table.bytes)
        result.add(data.bytes)
        return Array(result.data)
    }
}
