import Darwin

/// Reads a file piece by piece. Every read is checked against the size of the file first.
///
/// The file isn't mapped into memory, because a mapped file that shrinks or whose drive is unplugged ends the program.
final class FileBytes {
    /// What tells one state of a file from another.
    struct Stamp: Hashable {
        var device: Int32
        var inode: UInt64
        var size: Int64
        var modified: Int64
        var changed: Int64

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = Self.nanoseconds(info.st_mtimespec)
            changed = Self.nanoseconds(info.st_ctimespec)
        }

        /// Doesn't follow symbolic links. `nil` if the file can't be looked at.
        init?(path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            self.init(info)
        }

        /// Wraps instead of trapping, because a damaged file system can hold any date.
        private static func nanoseconds(_ time: timespec) -> Int64 {
            Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec)
        }
    }

    static let pieceSize = 1 << 20

    let size: Int
    let opened: Stamp
    private let descriptor: Int32
    private var piece = [UInt8](repeating: 0, count: FileBytes.pieceSize)

    /// Symbolic links are followed only if asked, because a link in a staging folder isn't a frame.
    init(path: String, followingLinks: Bool = true) throws(Damage) {
        // Without O_NONBLOCK, opening a named pipe would wait forever.
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | (followingLinks ? 0 : O_NOFOLLOW)
        descriptor = open(path, flags)
        guard descriptor >= 0 else { throw .system(errno) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw .system(code)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw .broken("it isn't a file")
        }
        opened = Stamp(info)
        size = Int(info.st_size)
    }

    deinit { close(descriptor) }

    /// Whether the file is still as it was when it was opened.
    func isUnchanged() -> Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0 && Stamp(info) == opened
    }

    /// Checks that a stretch of the file exists. Both numbers may come from a damaged file.
    func range(at offset: Int, count: Int) throws(Damage) -> Range<Int> {
        guard offset >= 0, count >= 0 else { throw .broken("a size in the file is impossible") }
        guard offset <= size, count <= size - offset else { throw .cutShort }
        return offset..<(offset + count)
    }

    /// Replaces the contents of `buffer`, so that one buffer can serve many reads.
    func load(_ wanted: Range<Int>, into buffer: inout [UInt8]) throws(Damage) {
        let range = try range(at: wanted.lowerBound, count: wanted.count)
        if buffer.count != range.count { buffer = [UInt8](repeating: 0, count: range.count) }
        let failure = buffer.withUnsafeMutableBytes { fill($0, from: range.lowerBound) }
        if let failure { throw failure }
    }

    func bytes(at offset: Int, count: Int) throws(Damage) -> [UInt8] {
        let range = try range(at: offset, count: count)
        var buffer: [UInt8] = []
        try load(range, into: &buffer)
        return buffer
    }

    /// Hands over a stretch of the file in order, at most `pieceSize` bytes at a time.
    func forEachPiece(
        in wanted: Range<Int>, _ body: (UnsafeRawBufferPointer) throws(Damage) -> Void
    ) throws(Damage) {
        let range = try range(at: wanted.lowerBound, count: wanted.count)
        var offset = range.lowerBound
        while offset < range.upperBound {
            let count = min(Self.pieceSize, range.upperBound - offset)
            let failure = piece.withUnsafeMutableBytes { bytes -> Damage? in
                let part = UnsafeMutableRawBufferPointer(rebasing: bytes[..<count])
                if let failure = fill(part, from: offset) { return failure }
                do throws(Damage) {
                    try body(UnsafeRawBufferPointer(part))
                    return nil
                } catch {
                    return error
                }
            }
            if let failure { throw failure }
            offset += count
        }
    }

    /// Whether a stretch of the file holds nothing but zeros.
    func isBlank(_ range: Range<Int>) throws(Damage) -> Bool {
        var blank = true
        try forEachPiece(in: range) { piece throws(Damage) in
            if blank, piece.contains(where: { $0 != 0 }) { blank = false }
        }
        return blank
    }

    private func fill(_ buffer: UnsafeMutableRawBufferPointer, from start: Int) -> Damage? {
        var done = 0
        while done < buffer.count {
            let count = pread(
                descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(start + done))
            if count < 0 {
                if errno == EINTR { continue }
                return .system(errno)
            }
            // The file has shrunk since it was opened.
            if count == 0 { return .cutShort }
            done += count
        }
        return nil
    }
}

/// Reads numbers and names one after the other.
struct Cursor {
    let file: FileBytes
    let bigEndian: Bool
    private(set) var offset: Int
    private var page: [UInt8] = []
    private var pageStart = 0

    init(_ file: FileBytes, at offset: Int, bigEndian: Bool) {
        self.file = file
        self.offset = offset
        self.bigEndian = bigEndian
    }

    mutating func skip(_ count: Int) throws(Damage) {
        offset = try file.range(at: offset, count: count).upperBound
    }

    mutating func byte() throws(Damage) -> UInt8 {
        if offset < pageStart || offset - pageStart >= page.count {
            _ = try file.range(at: offset, count: 1)
            pageStart = offset
            try file.load(offset..<min(file.size, offset + 4096), into: &page)
        }
        defer { offset += 1 }
        return page[offset - pageStart]
    }

    mutating func number<Number: FixedWidthInteger>(_: Number.Type) throws(Damage) -> Number {
        var value: UInt64 = 0
        let count = Number.bitWidth / 8
        for index in 0..<count {
            let next = UInt64(try byte())
            value |= next << UInt64(8 * (bigEndian ? count - 1 - index : index))
        }
        return Number(truncatingIfNeeded: value)
    }

    /// A number used as a size or a position, refused if it is negative or too large to be one.
    mutating func length<Number: FixedWidthInteger>(_ type: Number.Type) throws(Damage) -> Int {
        guard let value = Int(exactly: try number(type)), value >= 0 else {
            throw .broken("a size in the file is impossible")
        }
        return value
    }

    /// Text up to a zero byte.
    mutating func name(atMost limit: Int = 255) throws(Damage) -> String {
        var bytes: [UInt8] = []
        while true {
            let next = try byte()
            if next == 0 { return String(decoding: bytes, as: UTF8.self) }
            guard bytes.count < limit else { throw .broken("a name in the file is too long") }
            bytes.append(next)
        }
    }
}

/// Multiplies sizes that may come from a damaged file.
func product(_ factors: Int...) throws(Damage) -> Int {
    var result = 1
    for factor in factors {
        let (value, overflow) = result.multipliedReportingOverflow(by: factor)
        guard !overflow, factor >= 0 else { throw .broken("the image size is impossible") }
        result = value
    }
    return result
}

/// Adds sizes that may come from a damaged file.
func sum(_ first: Int, _ second: Int) throws(Damage) -> Int {
    let (value, overflow) = first.addingReportingOverflow(second)
    guard !overflow else { throw .broken("the image size is impossible") }
    return value
}

func dividedUp(_ value: Int, by divisor: Int) -> Int {
    value / divisor + (value % divisor == 0 ? 0 : 1)
}
