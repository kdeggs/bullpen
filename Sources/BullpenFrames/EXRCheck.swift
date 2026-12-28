/// Checks every part and chunk of an OpenEXR file: scan lines, tiles, several parts and deep data.
///
/// The table of chunk positions is written last, so a render that was stopped leaves it empty. Most kinds of
/// compression also carry checksums or counts that show whether the pixels are whole.
struct EXRCheck {
    static let signature: [UInt8] = [0x76, 0x2F, 0x31, 0x01]

    enum Compression: UInt8 {
        case none, rle, zips, zip, piz, pxr24, b44, b44a, dwaa, dwab, htj2k256, htj2k32

        var linesPerChunk: Int {
            switch self {
            case .none, .rle, .zips: 1
            case .zip, .pxr24: 16
            case .piz, .b44, .b44a, .dwaa, .htj2k32: 32
            case .dwab, .htj2k256: 256
            }
        }
    }

    struct Channel {
        enum Kind: Int32 {
            case integer, half, float

            var bytes: Int { self == .half ? 2 : 4 }
        }

        var name: String
        var kind: Kind
        var stepX: Int
        var stepY: Int

        /// The last part of a name such as `View Layer.Combined.R`.
        var isColor: Bool {
            ["R", "G", "B", "Y"].contains(name.split(separator: ".").last.map(String.init) ?? "")
        }
    }

    /// A rectangle of pixels. Both ends belong to it, as in the file.
    struct Box {
        var minX: Int
        var minY: Int
        var maxX: Int
        var maxY: Int

        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }

        init(_ cursor: inout Cursor) throws(Damage) {
            minX = Int(try cursor.number(Int32.self))
            minY = Int(try cursor.number(Int32.self))
            maxX = Int(try cursor.number(Int32.self))
            maxY = Int(try cursor.number(Int32.self))
            guard maxX >= minX, maxY >= minY else { throw .broken("the image size is impossible") }
        }

        init(minX: Int, minY: Int, maxX: Int, maxY: Int) {
            (self.minX, self.minY, self.maxX, self.maxY) = (minX, minY, maxX, maxY)
        }

        /// How many samples a channel has in this box, if it only has every `step`th column and row.
        func samples(_ channel: Channel) -> (columns: Int, rows: Int) {
            func count(_ low: Int, _ high: Int, _ step: Int) -> Int {
                let (first, last) = (low - 1, high)
                return (last >= 0 ? last / step : -dividedUp(-last, by: step))
                    - (first >= 0 ? first / step : -dividedUp(-first, by: step))
            }
            return (count(minX, maxX, channel.stepX), count(minY, maxY, channel.stepY))
        }
    }

    private struct Tiles {
        var width: Int
        var height: Int
        /// 0 is one level, 1 is smaller and smaller copies, 2 is copies shrunk separately in each direction.
        var mode: UInt8
        var roundsUp: Bool

        func levels(of size: Int) -> Int {
            let floor = Int.bitWidth - 1 - size.leadingZeroBitCount
            return floor + (roundsUp && size & (size - 1) != 0 ? 1 : 0) + 1
        }

        func size(of size: Int, level: Int) -> Int {
            max(1, roundsUp ? dividedUp(size, by: 1 << level) : size >> level)
        }
    }

    private struct Part {
        var channels: [Channel] = []
        var compression: Compression?
        var data: Box?
        var display: Box?
        var tiles: Tiles?
        var type: String?
        var chunkCount: Int?

        var isDeep: Bool { type == "deepscanline" || type == "deeptile" }
    }

    /// Where a chunk belongs: its box, and the numbers in front of it in the file.
    private struct Place {
        var box: Box
        var coordinates: [Int]
    }

    private let file: FileBytes
    private let codecs: EXRCodecs
    private let isMultiPart: Bool
    private var proof = FrameFile.Proof.checksums
    /// All chunks together can't take more room than the file has. A file that claims so would take forever.
    private var chunkBytes = 0

    static func check(_ file: FileBytes) throws(Damage) -> FrameFile {
        var cursor = Cursor(file, at: signature.count, bigEndian: false)
        let version = try cursor.number(UInt32.self)
        guard version & 0xFF == 2, version & ~0x1EFF == 0 else {
            throw .broken("this version of OpenEXR is unknown")
        }
        var check = EXRCheck(
            file: file, codecs: EXRCodecs(file: file, inflater: try Inflater()),
            isMultiPart: version & 0x1000 != 0)
        return try check.run(&cursor, isTiled: version & 0x200 != 0)
    }

    private init(file: FileBytes, codecs: EXRCodecs, isMultiPart: Bool) {
        self.file = file
        self.codecs = codecs
        self.isMultiPart = isMultiPart
    }

    private mutating func run(_ cursor: inout Cursor, isTiled: Bool) throws(Damage) -> FrameFile {
        var parts: [Part] = []
        while let part = try header(&cursor) {
            parts.append(part)
            guard isMultiPart else { break }
        }
        var tables = cursor.offset
        for index in parts.indices {
            if !isMultiPart, !parts[index].isDeep {
                parts[index].type = isTiled ? "tiledimage" : "scanlineimage"
            }
            tables = try chunks(of: parts[index], number: index, table: tables)
        }
        guard let first = parts.first, let display = first.display ?? first.data else {
            throw .broken("the OpenEXR file has no image")
        }
        let channel = first.channels.first(where: \.isColor) ?? first.channels.first
        return FrameFile(
            format: .openEXR, proof: proof, size: PixelSize(width: display.width, height: display.height),
            bitsPerChannel: channel.map { $0.kind.bytes * 8 }, isFloat: channel?.kind != .integer,
            byteCount: Int64(file.size))
    }

    // MARK: Headers

    /// Reads one header, or nothing at the end of the list of headers.
    private func header(_ cursor: inout Cursor) throws(Damage) -> Part? {
        var part = Part()
        var isEmpty = true
        while true {
            let name = try cursor.name()
            if name.isEmpty {
                if isEmpty { return nil }
                break
            }
            isEmpty = false
            _ = try cursor.name()
            let length = try cursor.length(Int32.self)
            let end = try file.range(at: cursor.offset, count: length).upperBound
            var value = cursor
            switch name {
            case "channels": part.channels = try channels(&value)
            case "compression":
                guard let compression = Compression(rawValue: try value.byte()) else {
                    throw .broken("this kind of OpenEXR compression is unknown")
                }
                part.compression = compression
            case "dataWindow": part.data = try Box(&value)
            case "displayWindow": part.display = try Box(&value)
            case "tiles":
                let width = try value.length(UInt32.self)
                let height = try value.length(UInt32.self)
                let mode = try value.byte()
                guard width > 0, height > 0, mode & 0xF <= 2 else { throw .broken("the tiles have no size") }
                part.tiles = Tiles(width: width, height: height, mode: mode & 0xF, roundsUp: mode >> 4 == 1)
            case "type":
                let bytes = try file.bytes(at: cursor.offset, count: min(length, 32))
                part.type = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            case "chunkCount": part.chunkCount = try value.length(Int32.self)
            default: break
            }
            cursor = Cursor(file, at: end, bigEndian: false)
        }
        return part
    }

    private func channels(_ cursor: inout Cursor) throws(Damage) -> [Channel] {
        var channels: [Channel] = []
        while true {
            let name = try cursor.name()
            if name.isEmpty { return channels }
            guard let kind = Channel.Kind(rawValue: try cursor.number(Int32.self)) else {
                throw .broken("an OpenEXR channel has an unknown type")
            }
            // Whether the channel is linear, and three unused bytes.
            try cursor.skip(4)
            let stepX = try cursor.length(Int32.self)
            let stepY = try cursor.length(Int32.self)
            guard stepX > 0, stepY > 0 else { throw .broken("an OpenEXR channel is wrong") }
            channels.append(Channel(name: name, kind: kind, stepX: stepX, stepY: stepY))
        }
    }

    // MARK: Chunks

    /// Checks all chunks of one part and returns where the next part's table starts.
    private mutating func chunks(of part: Part, number: Int, table: Int) throws(Damage) -> Int {
        guard let data = part.data, let compression = part.compression, !part.channels.isEmpty,
            let type = part.type
        else { throw .broken("the OpenEXR header is incomplete") }
        let isTiled = type == "tiledimage" || type == "deeptile"
        guard isTiled || type == "scanlineimage" || type == "deepscanline" else {
            throw .broken("this kind of OpenEXR part is unknown")
        }
        guard !isTiled || part.tiles != nil else { throw .broken("the tiles have no size") }

        let levels = isTiled ? try levels(of: part.tiles!, in: data) : []
        var count = dividedUp(data.height, by: compression.linesPerChunk)
        if isTiled {
            count = 0
            for level in levels { count = try sum(count, try product(level.columns, level.rows)) }
        }
        guard part.chunkCount == nil || part.chunkCount == count else {
            throw .broken("parts of the image are missing")
        }
        // Checked before the loop, because a damaged size could ask for billions of chunks.
        let end = try file.range(at: table, count: try product(count, 8)).upperBound

        var positions = Cursor(file, at: table, bigEndian: false)
        if isTiled, let tiles = part.tiles {
            for level in levels {
                for row in 0..<level.rows {
                    for column in 0..<level.columns {
                        let x = data.minX + column * tiles.width
                        let y = data.minY + row * tiles.height
                        let box = Box(
                            minX: x, minY: y, maxX: min(x + tiles.width, data.minX + level.width) - 1,
                            maxY: min(y + tiles.height, data.minY + level.height) - 1)
                        let place = Place(box: box, coordinates: [column, row, level.x, level.y])
                        try chunk(place, of: part, compression, number: number, at: &positions)
                    }
                }
            }
        } else {
            for index in 0..<count {
                let y = data.minY + index * compression.linesPerChunk
                var box = data
                box.minY = y
                box.maxY = min(y + compression.linesPerChunk - 1, data.maxY)
                try chunk(
                    Place(box: box, coordinates: [y]), of: part, compression, number: number, at: &positions)
            }
        }
        return end
    }

    private struct Level {
        var x: Int
        var y: Int
        var width: Int
        var height: Int
        var columns: Int
        var rows: Int
    }

    private func levels(of tiles: Tiles, in data: Box) throws(Damage) -> [Level] {
        func level(_ x: Int, _ y: Int) -> Level {
            let width = tiles.size(of: data.width, level: x)
            let height = tiles.size(of: data.height, level: y)
            return Level(
                x: x, y: y, width: width, height: height, columns: dividedUp(width, by: tiles.width),
                rows: dividedUp(height, by: tiles.height))
        }
        switch tiles.mode {
        case 0: return [level(0, 0)]
        case 1: return (0..<tiles.levels(of: max(data.width, data.height))).map { level($0, $0) }
        default:
            return (0..<tiles.levels(of: data.height)).flatMap { y in
                (0..<tiles.levels(of: data.width)).map { x in level(x, y) }
            }
        }
    }

    private mutating func chunk(
        _ place: Place, of part: Part, _ compression: Compression, number: Int, at positions: inout Cursor
    ) throws(Damage) {
        let position = try positions.length(UInt64.self)
        // The table is filled with zeros first and completed when the file is closed.
        guard position > 0 else { throw .cutShort }
        var cursor = Cursor(file, at: position, bigEndian: false)
        if isMultiPart {
            guard try cursor.number(Int32.self) == number else {
                throw .broken("a chunk is in the wrong place")
            }
        }
        for coordinate in place.coordinates {
            guard Int(try cursor.number(Int32.self)) == coordinate else {
                throw .broken("a chunk is in the wrong place")
            }
        }
        if part.isDeep {
            try deepChunk(place, compression, &cursor)
            return
        }

        let length = try cursor.length(Int32.self)
        let range = try file.range(at: cursor.offset, count: length)
        try claim(range)
        var expected = 0
        for channel in part.channels {
            let (columns, rows) = place.box.samples(channel)
            expected = try sum(expected, try product(columns, rows, channel.kind.bytes))
        }
        guard length <= expected else { throw .broken("a chunk is larger than its pixels") }
        guard length > 0 || expected == 0 else { throw .broken("a chunk is empty") }
        // Pixels that don't get smaller are stored as they are.
        if length == expected {
            _ = try file.isBlank(range)
            if expected > 0 { proof = .structure }
            return
        }
        let result = try codecs.check(
            range, compression, channels: part.channels, box: place.box, expecting: expected)
        if result != .checksums { proof = .structure }
    }

    /// Deep pixels come as a table of sample counts and the samples, each with its own size.
    private mutating func deepChunk(
        _ place: Place, _ compression: Compression, _ cursor: inout Cursor
    ) throws(Damage) {
        let tableLength = try cursor.length(UInt64.self)
        let dataLength = try cursor.length(UInt64.self)
        let unpackedLength = try cursor.length(UInt64.self)
        let table = try file.range(at: cursor.offset, count: tableLength)
        let data = try file.range(at: table.upperBound, count: dataLength)
        try claim(table)
        try claim(data)
        let tableSize = try product(place.box.width, place.box.height, 4)
        for (range, expected) in [(table, tableSize), (data, unpackedLength)] where range.count != expected {
            guard range.count < expected else { throw .broken("a chunk is larger than its pixels") }
            guard [.rle, .zips, .zip].contains(compression) else { throw .broken("pixels are missing") }
            let result = try codecs.check(
                range, compression, channels: [], box: place.box, expecting: expected)
            if result != .checksums { proof = .structure }
        }
        if table.count == tableSize || data.count == unpackedLength {
            _ = try file.isBlank(table.lowerBound..<data.upperBound)
            proof = .structure
        }
    }

    private mutating func claim(_ range: Range<Int>) throws(Damage) {
        chunkBytes = try sum(chunkBytes, range.count)
        guard chunkBytes <= file.size else { throw .broken("the chunks have impossible sizes") }
    }
}
