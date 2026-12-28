import zlib

/// Unpacks zlib data to prove that it is whole. The result is counted, not kept, so memory use stays small.
///
/// zlib data ends with a checksum of everything before it, which `finish` relies on.
final class Inflater {
    private static let bufferSize = 1 << 18
    /// zlib remembers this address, so it must not move.
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16)
    private var expected = 0
    private var produced = 0
    private var hasEnded = false

    init() throws(Damage) {
        stream.initialize(to: z_stream())
        guard inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw .system(ENOMEM)
        }
    }

    deinit {
        inflateEnd(stream)
        stream.deallocate()
        buffer.deallocate()
    }

    func start(expecting count: Int) {
        inflateReset(stream)
        expected = count
        produced = 0
        hasEnded = false
    }

    /// Takes the next part of the packed data. `visit` gets each unpacked part and its position.
    func feed(
        _ input: UnsafeRawBufferPointer,
        visit: (UnsafeRawBufferPointer, Int) throws(Damage) -> Void = { (_, _) throws(Damage) in }
    ) throws(Damage) {
        guard !hasEnded, let start = input.baseAddress, input.count <= Int(UInt32.max) else { return }
        stream.pointee.next_in = UnsafeMutablePointer(mutating: start.assumingMemoryBound(to: Bytef.self))
        stream.pointee.avail_in = uInt(input.count)
        repeat {
            stream.pointee.next_out = buffer.baseAddress!.assumingMemoryBound(to: Bytef.self)
            stream.pointee.avail_out = uInt(Self.bufferSize)
            let result = inflate(stream, Z_NO_FLUSH)
            let count = Self.bufferSize - Int(stream.pointee.avail_out)
            guard count <= expected - produced else { throw .broken("it holds more pixels than its size") }
            if count > 0 {
                try visit(UnsafeRawBufferPointer(rebasing: buffer[..<count]), produced)
                produced += count
            }
            switch result {
            case Z_STREAM_END:
                hasEnded = true
                return
            case Z_OK: continue
            // Nothing left to do until more data comes.
            case Z_BUF_ERROR: return
            default: throw .broken("compressed pixels can't be unpacked")
            }
        } while stream.pointee.avail_in > 0 || stream.pointee.avail_out == 0
    }

    func finish() throws(Damage) {
        guard hasEnded, produced == expected else { throw .broken("pixels are missing") }
    }

    /// Checks one complete piece of zlib data in the file.
    func check(_ range: Range<Int>, of file: FileBytes, expecting count: Int) throws(Damage) {
        start(expecting: count)
        try file.forEachPiece(in: range) { piece throws(Damage) in try feed(piece) }
        try finish()
    }
}
