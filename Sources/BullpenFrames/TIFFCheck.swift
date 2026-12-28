/// Checks every image in a TIFF or BigTIFF: that each strip or tile is in the file, and unpacks to its full size.
struct TIFFCheck {
    static let signatures: [[UInt8]] = [
        [0x49, 0x49, 42, 0], [0x4D, 0x4D, 0, 42], [0x49, 0x49, 43, 0], [0x4D, 0x4D, 0, 43],
    ]

    private enum Tag {
        static let subfileType: UInt16 = 254
        static let width: UInt16 = 256
        static let height: UInt16 = 257
        static let bitsPerSample: UInt16 = 258
        static let compression: UInt16 = 259
        static let photometric: UInt16 = 262
        static let fillOrder: UInt16 = 266
        static let stripOffsets: UInt16 = 273
        static let samplesPerPixel: UInt16 = 277
        static let rowsPerStrip: UInt16 = 278
        static let stripByteCounts: UInt16 = 279
        static let resolutions: [UInt16] = [282, 283]
        static let planar: UInt16 = 284
        static let tileWidth: UInt16 = 322
        static let tileHeight: UInt16 = 323
        static let tileOffsets: UInt16 = 324
        static let tileByteCounts: UInt16 = 325
        static let subImages: UInt16 = 330
        static let sampleFormat: UInt16 = 339
        static let metadata: [UInt16] = [34665, 34853]
    }

    private struct Field {
        var type: UInt16
        var count: Int
        /// Where the values are.
        var values: Range<Int>
    }

    private struct Image {
        var size: PixelSize
        var bits: Int
        var isFloat: Bool
        var isWhole: Bool
    }

    private let file: FileBytes
    private let bigEndian: Bool
    private let isBig: Bool
    private let inflater: Inflater
    private var visited: Set<Int> = []
    private var proof = FrameFile.Proof.checksums
    /// All strips and tiles together can't take more room than the file has. A file that claims so would take forever.
    private var pixelBytes = 0
    /// The last thing in the file, and whether zeros at its end could be black pixels.
    private var last = (end: 0, range: 0..<0, mayBeBlank: false)

    static func check(_ file: FileBytes) throws(Damage) -> FrameFile {
        var check = try TIFFCheck(file)
        return try check.run()
    }

    private init(_ file: FileBytes) throws(Damage) {
        self.file = file
        let start = try file.bytes(at: 0, count: 4)
        bigEndian = start[0] == 0x4D
        isBig = start[2] == 43 || start[3] == 43
        inflater = try Inflater()
    }

    private mutating func run() throws(Damage) -> FrameFile {
        var cursor = Cursor(file, at: 4, bigEndian: bigEndian)
        if isBig {
            guard try cursor.number(UInt16.self) == 8, try cursor.number(UInt16.self) == 0 else {
                throw .broken("the TIFF header is wrong")
            }
        }
        var next = try position(&cursor)
        var images: [Image] = []
        while next != 0 {
            let (image, following) = try directory(at: next, isImage: true)
            if let image { images.append(image) }
            next = following
        }
        guard let first = images.first(where: \.isWhole) ?? images.first else {
            throw .broken("the TIFF has no image")
        }
        try refuseBlankEnd()
        return FrameFile(
            format: .tiff, proof: proof, size: first.size, bitsPerChannel: first.bits, isFloat: first.isFloat,
            byteCount: Int64(file.size))
    }

    private func position(_ cursor: inout Cursor) throws(Damage) -> Int {
        isBig ? try cursor.length(UInt64.self) : try cursor.length(UInt32.self)
    }

    // MARK: Directories

    private mutating func directory(at offset: Int, isImage: Bool) throws(Damage) -> (Image?, next: Int) {
        guard visited.insert(offset).inserted, visited.count <= 10_000 else {
            throw .broken("the TIFF directories go in circles")
        }
        var cursor = Cursor(file, at: offset, bigEndian: bigEndian)
        let count = isBig ? try cursor.length(UInt64.self) : try cursor.length(UInt16.self)
        guard count > 0 else { throw .broken("a TIFF directory is empty") }
        _ = try file.range(at: cursor.offset, count: try product(count, isBig ? 20 : 12))

        var fields: [UInt16: Field] = [:]
        for _ in 0..<count {
            let tag = try cursor.number(UInt16.self)
            fields[tag] = try field(&cursor)
        }
        let next = isImage ? try position(&cursor) : 0
        note(offset..<cursor.offset, mayBeBlank: true)

        for tag in Tag.metadata {
            guard let field = fields[tag], let offset = try numbers(field).first else { continue }
            _ = try directory(at: offset, isImage: false)
        }
        for tag in Tag.resolutions {
            guard let field = fields[tag], field.type == 5, field.count > 0 else { continue }
            var cursor = Cursor(file, at: field.values.lowerBound + 4, bigEndian: bigEndian)
            guard try cursor.number(UInt32.self) != 0 else { throw .broken("the TIFF resolution is blank") }
        }
        guard isImage else { return (nil, 0) }
        if let field = fields[Tag.subImages] {
            for offset in try numbers(field) {
                // Smaller versions may be chained to each other too.
                var next = offset
                while next != 0 { next = try directory(at: next, isImage: true).next }
            }
        }
        return (try image(fields), next)
    }

    private mutating func field(_ cursor: inout Cursor) throws(Damage) -> Field {
        let type = try cursor.number(UInt16.self)
        let count = isBig ? try cursor.length(UInt64.self) : try cursor.length(UInt32.self)
        let width: Int =
            switch type {
            case 1, 2, 6, 7: 1
            case 3, 8: 2
            case 4, 9, 11, 13: 4
            case 5, 10, 12, 16, 17, 18: 8
            default: throw .broken("a TIFF field has an unknown type")
            }
        let length = try product(count, width)
        let room = isBig ? 8 : 4
        let start = cursor.offset
        if length <= room {
            try cursor.skip(room)
            return Field(type: type, count: count, values: start..<(start + length))
        }
        let values = try placed(at: try position(&cursor), count: length)
        note(values, mayBeBlank: false)
        return Field(type: type, count: count, values: values)
    }

    /// Nothing can lie in the header, so a position there was never filled in.
    private func placed(at offset: Int, count: Int) throws(Damage) -> Range<Int> {
        guard offset >= 8 else { throw .broken("a TIFF position is blank") }
        return try file.range(at: offset, count: count)
    }

    private func number(_ fields: [UInt16: Field], _ tag: UInt16) throws(Damage) -> Int? {
        guard let field = fields[tag] else { return nil }
        return try numbers(field).first
    }

    private func numbers(_ field: Field) throws(Damage) -> [Int] {
        var cursor = Cursor(file, at: field.values.lowerBound, bigEndian: bigEndian)
        var result: [Int] = []
        for _ in 0..<field.count {
            switch field.type {
            case 1: result.append(Int(try cursor.byte()))
            case 3: result.append(try cursor.length(UInt16.self))
            case 4, 13: result.append(try cursor.length(UInt32.self))
            case 16, 18: result.append(try cursor.length(UInt64.self))
            default: throw .broken("a TIFF field has the wrong type")
            }
        }
        return result
    }

    // MARK: Pixels

    private mutating func image(_ fields: [UInt16: Field]) throws(Damage) -> Image? {
        guard let width = try number(fields, Tag.width), let height = try number(fields, Tag.height),
            width > 0, height > 0
        else {
            throw .broken("the TIFF has no size")
        }
        let samples = try number(fields, Tag.samplesPerPixel) ?? 1
        var depths = [1]
        if let field = fields[Tag.bitsPerSample] { depths = try numbers(field) }
        guard samples > 0, let bits = depths.first, depths.allSatisfy({ (1...64).contains($0) }),
            depths.count == samples || Set(depths).count == 1
        else { throw .broken("the TIFF pixel format is wrong") }
        let isPlanar = try number(fields, Tag.planar) == 2

        /// The bytes in one unpacked row of one plane.
        func rowBytes(_ width: Int, plane: Int) throws(Damage) -> Int {
            var bitsPerPixel = isPlanar && depths.count > plane ? depths[plane] : bits
            if !isPlanar {
                bitsPerPixel =
                    depths.count == samples ? depths.reduce(0, +) : try product(bits, samples)
            }
            return dividedUp(try product(width, bitsPerPixel), by: 8)
        }

        var expected: [Int] = []
        let isTiled = fields[Tag.tileOffsets] != nil
        let planes = isPlanar ? samples : 1
        let offsetTag = isTiled ? Tag.tileOffsets : Tag.stripOffsets
        let countTag = isTiled ? Tag.tileByteCounts : Tag.stripByteCounts
        guard let offsetField = fields[offsetTag], let countField = fields[countTag] else {
            throw .broken("the TIFF has no pixels")
        }
        // Checked before the list is built, because a damaged size could ask for billions of parts.
        func requireParts(_ count: Int) throws(Damage) {
            guard try product(count, planes) == offsetField.count, countField.count == offsetField.count
            else {
                throw .broken("parts of the TIFF image are missing")
            }
        }
        if isTiled {
            guard let tileWidth = try number(fields, Tag.tileWidth),
                let tileHeight = try number(fields, Tag.tileHeight),
                tileWidth > 0, tileHeight > 0
            else { throw .broken("the TIFF tiles have no size") }
            let count = try product(dividedUp(width, by: tileWidth), dividedUp(height, by: tileHeight))
            try requireParts(count)
            for plane in 0..<planes {
                let bytes = try product(try rowBytes(tileWidth, plane: plane), tileHeight)
                expected += Array(repeating: bytes, count: count)
            }
        } else {
            let rows = min(try number(fields, Tag.rowsPerStrip) ?? height, height)
            guard rows > 0 else { throw .broken("the TIFF strips have no size") }
            let count = dividedUp(height, by: rows)
            try requireParts(count)
            for plane in 0..<planes {
                let row = try rowBytes(width, plane: plane)
                expected += Array(repeating: try product(row, rows), count: count - 1)
                expected.append(try product(row, height - rows * (count - 1)))
            }
        }

        let offsets = try numbers(offsetField)
        let counts = try numbers(countField)
        let compression = try number(fields, Tag.compression) ?? 1
        // In these two cases the bytes can't be compared with the size of the image.
        let photometric = try number(fields, Tag.photometric)
        let fillOrder = try number(fields, Tag.fillOrder)
        let hasOwnLayout = photometric == 6 || (fillOrder == 2 && compression != 1)
        for index in offsets.indices {
            let range = try placed(at: offsets[index], count: counts[index])
            pixelBytes = try sum(pixelBytes, range.count)
            guard !range.isEmpty, pixelBytes <= file.size else {
                throw .broken("the TIFF strips have impossible sizes")
            }
            try check(
                range, compression: hasOwnLayout && compression != 7 ? nil : compression,
                expecting: expected[index])
        }

        let sampleFormat = try number(fields, Tag.sampleFormat) ?? 1
        guard (1...6).contains(sampleFormat) else { throw .broken("the TIFF pixel format is wrong") }
        return Image(
            size: PixelSize(width: width, height: height), bits: bits, isFloat: sampleFormat == 3,
            isWhole: ((try number(fields, Tag.subfileType) ?? 0) & 1) == 0)
    }

    private mutating func check(
        _ range: Range<Int>, compression: Int?, expecting count: Int
    ) throws(Damage) {
        var packed: [UInt8] = []
        switch compression {
        case 8, 32946:
            try inflater.check(range, of: file, expecting: count)
            note(range, mayBeBlank: false)
            return
        case 5:
            try file.load(range, into: &packed)
            try LZW.check(packed, expecting: count)
            note(range, mayBeBlank: false)
        case 7:
            _ = try JPEGCheck.check(file, in: range, needsTables: false)
            note(range, mayBeBlank: false)
        case 32773:
            try file.load(range, into: &packed)
            try PackBits.check(packed, expecting: count)
            note(range, mayBeBlank: true)
        default:
            if compression == 1, range.count < count { throw .broken("pixels are missing") }
            _ = try file.isBlank(range)
            note(range, mayBeBlank: compression == 1 || compression == nil)
        }
        proof = .structure
    }

    // MARK: The end of the file

    private mutating func note(_ range: Range<Int>, mayBeBlank: Bool) {
        if range.upperBound > last.end { last = (range.upperBound, range, mayBeBlank) }
    }

    /// A color profile or packed pixels never end in this many zeros, but a file does whose end never reached the disk.
    private func refuseBlankEnd() throws(Damage) {
        let length = 256
        guard !last.mayBeBlank, last.range.count >= length else { return }
        if try file.isBlank((last.end - length)..<last.end) { throw .broken("the end of the file is blank") }
    }
}

/// LZW as TIFF uses it: codes of 9 to 12 bits, highest bit first, with a code that marks the end.
enum LZW {
    private static let clear = 256
    private static let end = 257

    /// Counts the bytes that would come out. Only the length of each table entry is needed for that.
    static func check(_ data: [UInt8], expecting expected: Int) throws(Damage) {
        var lengths = [Int](repeating: 1, count: 4096)
        var next = 258
        var width = 9
        var previous: Int?
        var produced = 0
        var position = 0

        func code(_ width: Int, at position: Int) -> Int? {
            guard position + width <= data.count * 8 else { return nil }
            var value = 0
            for index in (position / 8)...((position + width - 1) / 8) {
                value = value << 8 | Int(data[index])
            }
            let extra = 7 - (position + width - 1) % 8
            return (value >> extra) & ((1 << width) - 1)
        }

        while produced < expected {
            guard let found = code(width, at: position) else { throw .broken("pixels are missing") }
            position += width
            if found == clear {
                next = 258
                width = 9
                previous = nil
                continue
            }
            guard found != end else { throw .broken("pixels are missing") }
            // A code may be the one that is just being added, but nothing beyond it.
            let isKnown = found < 256 || (found > end && found < next)
            if let last = previous {
                guard isKnown || found == next, next < 4096 else {
                    throw .broken("compressed pixels are wrong")
                }
                lengths[next] = lengths[last] + 1
                next += 1
                if next == (1 << width) - 1, width < 12 { width += 1 }
            } else if !isKnown {
                throw .broken("compressed pixels are wrong")
            }
            produced += lengths[found]
            previous = found
        }
        guard produced == expected else { throw .broken("it holds more pixels than its size") }

        // Writers differ in whether the last code widens the next one, and may clear the table first.
        if code(width, at: position) == clear {
            position += width
            width = 9
        }
        guard [width, width - 1, width + 1].contains(where: { code($0, at: position) == end }) else {
            throw .broken("the end of the compressed pixels is missing")
        }
    }
}

/// PackBits: a count, then either that many bytes or one byte to repeat.
enum PackBits {
    static func check(_ data: [UInt8], expecting expected: Int) throws(Damage) {
        var produced = 0
        var index = 0
        while produced < expected {
            guard index < data.count else { throw .broken("pixels are missing") }
            let count = Int(Int8(bitPattern: data[index]))
            index += 1
            if count >= 0 {
                index += count + 1
                produced += count + 1
            } else if count != -128 {
                index += 1
                produced += 1 - count
            }
            guard index <= data.count else { throw .broken("pixels are missing") }
        }
        guard produced == expected else { throw .broken("it holds more pixels than its size") }
    }
}
