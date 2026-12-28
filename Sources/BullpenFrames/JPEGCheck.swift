/// Follows a JPEG from marker to marker until the one that ends it.
///
/// JPEG has no checksums and no sizes for its pixel data, so damage inside that data can't be ruled out.
enum JPEGCheck {
    struct Header {
        var size: PixelSize
        var bits: Int
    }

    static func check(_ file: FileBytes) throws(Damage) -> FrameFile {
        guard let header = try check(file, in: 0..<file.size, needsTables: true) else {
            throw .broken("it holds no JPEG image")
        }
        return FrameFile(
            format: .jpeg, proof: .structure, size: header.size, bitsPerChannel: header.bits, isFloat: false,
            byteCount: Int64(file.size))
    }

    /// Checks one JPEG stream. Inside a TIFF, the tables may be kept elsewhere, and a stream may hold only tables.
    static func check(
        _ file: FileBytes, in range: Range<Int>, needsTables: Bool
    ) throws(Damage) -> Header? {
        var cursor = Cursor(file, at: range.lowerBound, bigEndian: true)
        guard try cursor.number(UInt16.self) == 0xFFD8 else { throw .broken("it isn't JPEG data") }
        var header: Header?
        var hasScan = false
        var hasTables = false
        var marker = try nextMarker(&cursor, before: range.upperBound)

        while true {
            switch marker {
            case 0xD9:
                guard cursor.offset <= range.upperBound else { throw .cutShort }
                if let header {
                    guard hasScan, hasTables || !needsTables else { throw .broken("the JPEG has no pixels") }
                    guard header.size.height > 0 else { throw .broken("the JPEG height is missing") }
                }
                return header
            case 0x01, 0xD0...0xD7, 0xD8:
                throw .broken("a JPEG marker is in the wrong place")
            default: break
            }

            let start = cursor.offset
            let length = try cursor.length(UInt16.self)
            guard length >= 2 else { throw .broken("a JPEG segment has an impossible size") }
            let end = try file.range(at: start, count: length).upperBound
            guard end <= range.upperBound else { throw .cutShort }

            switch marker {
            // C4, C8 and CC lie between the frame headers but mean something else.
            case 0xC0...0xCF where ![0xC4, 0xC8, 0xCC].contains(marker):
                guard length >= 8, header == nil else { throw .broken("the JPEG header is wrong") }
                let bits = Int(try cursor.byte())
                let height = Int(try cursor.number(UInt16.self))
                let width = Int(try cursor.number(UInt16.self))
                let channels = Int(try cursor.byte())
                guard width > 0, (2...16).contains(bits), channels > 0, length == 8 + 3 * channels else {
                    throw .broken("the JPEG header is wrong")
                }
                header = Header(size: PixelSize(width: width, height: height), bits: bits)
            case 0xC4, 0xCC: hasTables = true
            // The height may follow the first scan.
            case 0xDC:
                if header?.size.height == 0 { header?.size.height = Int(try cursor.number(UInt16.self)) }
            case 0xDA:
                guard header != nil else { throw .broken("the JPEG header is missing") }
                hasScan = true
                (marker, cursor) = try skipPixels(file, from: end, before: range.upperBound)
                continue
            default: break
            }
            cursor = Cursor(file, at: end, bigEndian: true)
            marker = try nextMarker(&cursor, before: range.upperBound)
        }
    }

    private static func nextMarker(_ cursor: inout Cursor, before end: Int) throws(Damage) -> UInt8 {
        guard try cursor.byte() == 0xFF else { throw .broken("a JPEG marker is missing") }
        var marker = try cursor.byte()
        // Any number of fill bytes may come first.
        while marker == 0xFF { marker = try cursor.byte() }
        guard cursor.offset <= end else { throw .cutShort }
        guard marker != 0 else { throw .broken("a JPEG marker is missing") }
        return marker
    }

    /// Finds the marker after a scan. Within a scan, FF is followed by 0 or by a restart marker, numbered 0 to 7.
    private static func skipPixels(
        _ file: FileBytes, from start: Int, before end: Int
    ) throws(Damage) -> (UInt8, Cursor) {
        var buffer: [UInt8] = []
        var offset = start
        var afterFF = false
        var restarts: UInt8 = 0
        while offset < end {
            try file.load(offset..<min(end, offset + FileBytes.pieceSize), into: &buffer)
            for (index, byte) in buffer.enumerated() {
                guard afterFF else {
                    afterFF = byte == 0xFF
                    continue
                }
                switch byte {
                case 0xFF: continue
                case 0: afterFF = false
                case 0xD0...0xD7:
                    guard byte - 0xD0 == restarts % 8 else { throw .broken("a part of the JPEG is missing") }
                    restarts = (restarts + 1) % 8
                    afterFF = false
                default: return (byte, Cursor(file, at: offset + index + 1, bigEndian: true))
                }
            }
            offset += buffer.count
        }
        throw .cutShort
    }
}
