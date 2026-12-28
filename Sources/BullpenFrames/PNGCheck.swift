import zlib

/// Follows a PNG from chunk to chunk, checks every checksum and unpacks all pixels.
enum PNGCheck {
    static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private struct Header {
        var width: Int
        var height: Int
        var depth: Int
        var color: UInt8
        var isInterlaced: Bool

        init(_ cursor: inout Cursor) throws(Damage) {
            width = try cursor.length(UInt32.self)
            height = try cursor.length(UInt32.self)
            depth = Int(try cursor.byte())
            color = try cursor.byte()
            let compression = try cursor.byte()
            let filter = try cursor.byte()
            let interlace = try cursor.byte()
            let depths: [Int] =
                switch color {
                case 0: [1, 2, 4, 8, 16]
                case 3: [1, 2, 4, 8]
                case 2, 4, 6: [8, 16]
                default: []
                }
            guard (1...Int(Int32.max)).contains(width), (1...Int(Int32.max)).contains(height),
                depths.contains(depth), compression == 0, filter == 0, interlace <= 1
            else { throw .broken("the PNG header is wrong") }
            isInterlaced = interlace == 1
        }

        /// The rows as they are stored, each with one byte in front that names its filter.
        func rows() throws(Damage) -> [(length: Int, count: Int)] {
            let channels = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4][Int(color)] ?? 1
            // The seven passes of an interlaced PNG: first column and row, then the steps between them.
            let passes =
                isInterlaced
                ? [
                    (0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2),
                    (0, 1, 1, 2),
                ] : [(0, 0, 1, 1)]
            var rows: [(length: Int, count: Int)] = []
            for (x, y, stepX, stepY) in passes where width > x && height > y {
                let pixels = dividedUp(width - x, by: stepX)
                let bits = try product(pixels, channels, depth)
                rows.append((dividedUp(bits, by: 8) + 1, dividedUp(height - y, by: stepY)))
            }
            return rows
        }
    }

    /// Finds the filter byte in front of each row while pixels are being unpacked.
    private struct RowStarts {
        var rows: [(length: Int, count: Int)]
        var next = 0

        mutating func check(_ bytes: UnsafeRawBufferPointer, at position: Int) throws(Damage) {
            while let row = rows.first, next - position < bytes.count {
                guard bytes[next - position] <= 4 else { throw .broken("a PNG row is wrong") }
                next += row.length
                rows[0].count -= 1
                if rows[0].count == 0 { rows.removeFirst() }
            }
        }
    }

    static func check(_ file: FileBytes) throws(Damage) -> FrameFile {
        var offset = signature.count
        var header: Header?
        var rowStarts = RowStarts(rows: [])
        let pixels = try Inflater()
        var hasPalette = false
        var pixelChunks = 0
        var pixelsHaveEnded = false

        while true {
            var cursor = Cursor(file, at: offset, bigEndian: true)
            let length = try cursor.length(UInt32.self)
            let type = try file.bytes(at: offset + 4, count: 4)
            let name = String(decoding: type, as: UTF8.self)
            guard length <= Int(Int32.max) else { throw .broken("a PNG chunk has an impossible size") }
            guard header != nil || name == "IHDR" else { throw .broken("the PNG header is missing") }

            let body = try file.range(at: offset + 8, count: length)
            _ = try file.range(at: body.upperBound, count: 4)
            let isPixels = name == "IDAT"
            if isPixels {
                guard !pixelsHaveEnded else { throw .broken("the PNG chunks are out of order") }
                pixelChunks += 1
            } else if pixelChunks > 0 {
                pixelsHaveEnded = true
            }

            var checksum = type.withUnsafeBufferPointer { crc32(0, $0.baseAddress, uInt($0.count)) }
            try file.forEachPiece(in: body) { piece throws(Damage) in
                checksum = crc32(
                    checksum, piece.baseAddress!.assumingMemoryBound(to: Bytef.self), uInt(piece.count))
                guard isPixels else { return }
                try pixels.feed(piece) { bytes, position throws(Damage) in
                    try rowStarts.check(bytes, at: position)
                }
            }
            var ending = Cursor(file, at: body.upperBound, bigEndian: true)
            guard try ending.number(UInt32.self) == UInt32(truncatingIfNeeded: checksum) else {
                throw .broken("a PNG checksum doesn't match")
            }

            switch name {
            case "IHDR":
                guard header == nil, length == 13 else { throw .broken("the PNG header is wrong") }
                var cursor = Cursor(file, at: body.lowerBound, bigEndian: true)
                let found = try Header(&cursor)
                let rows = try found.rows()
                var expected = 0
                for row in rows { expected = try sum(expected, try product(row.length, row.count)) }
                pixels.start(expecting: expected)
                rowStarts = RowStarts(rows: rows)
                header = found
            case "PLTE": hasPalette = true
            case "IEND":
                guard let header, length == 0 else { throw .broken("the end of the PNG is wrong") }
                guard header.color != 3 || hasPalette else { throw .broken("the PNG palette is missing") }
                try pixels.finish()
                return FrameFile(
                    format: .png, proof: .checksums,
                    size: PixelSize(width: header.width, height: header.height),
                    bitsPerChannel: header.color == 3 ? 8 : header.depth, isFloat: false,
                    byteCount: Int64(file.size))
            default: break
            }
            offset = ending.offset
        }
    }
}
