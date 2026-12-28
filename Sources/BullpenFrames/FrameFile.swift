import Foundation

/// A frame that has been read from its first byte to its last.
public struct FrameFile: Hashable, Sendable {
    public enum Format: Hashable, Sendable {
        case png, jpeg, tiff, openEXR
        /// A format Bullpen can't check, by its file extension.
        case other(String)
    }

    /// How much the check proves.
    public enum Proof: Hashable, Sendable {
        /// Everything is there, and it matches the checksums that the render program wrote.
        case checksums
        /// Everything is there, but some pixels have no checksum. Pixels that changed or turned to zeros in place may
        /// look like a real image.
        case structure
        /// The file is as long as it says it should be. Its contents weren't checked.
        case length
        /// Bullpen can't check this format. All that is known is that the file can be read and isn't empty.
        case none
    }

    public var format: Format
    public var proof: Proof
    /// For OpenEXR, the size of the full frame, even if only a part of it was rendered. Unknown for other formats.
    public var size: PixelSize?
    /// Bits in one color channel, such as 8 or 16. Unknown for other formats.
    public var bitsPerChannel: Int?
    /// Whether the channels hold floating point numbers.
    public var isFloat: Bool
    public var byteCount: Int64

    /// Reads the whole file and proves that it is complete.
    ///
    /// The format comes from the contents. A file whose name promises a format it doesn't have is damaged. Reading
    /// waits for the disk, so call this away from anything that must stay quick.
    public static func read(_ url: URL) throws(FrameProblem) -> FrameFile {
        try readWithStamp(url, followingLinks: true).frame
    }

    /// Also says which state of the file was read.
    static func readWithStamp(
        _ url: URL, followingLinks: Bool
    ) throws(FrameProblem) -> (frame: FrameFile, stamp: FileBytes.Stamp) {
        let name = url.lastPathComponent
        do throws(Damage) {
            let file = try FileBytes(path: url.plainPath, followingLinks: followingLinks)
            let result = Result { () throws(Damage) in
                try check(file, extension: url.pathExtension.lowercased())
            }
            // A file that is still being written looks damaged, and reading it again later may be all it needs.
            guard file.isUnchanged() else { throw .changing }
            return (try result.get(), file.opened)
        } catch {
            throw FrameProblem(file: name, damage: error)
        }
    }

    private static func check(_ file: FileBytes, extension name: String) throws(Damage) -> FrameFile {
        guard file.size > 0 else { throw .cutShort }
        let start = try file.bytes(at: 0, count: min(8, file.size))
        if start == PNGCheck.signature { return try PNGCheck.check(file) }
        if start.starts(with: [0xFF, 0xD8, 0xFF]) { return try JPEGCheck.check(file) }
        if start.starts(with: EXRCheck.signature) { return try EXRCheck.check(file) }
        if TIFFCheck.signatures.contains(where: { start.starts(with: $0) }) {
            return try TIFFCheck.check(file)
        }

        guard !["png", "jpg", "jpeg", "jpe", "tif", "tiff", "exr"].contains(name) else {
            throw .broken("it isn't \(name.uppercased()) data")
        }
        guard try !file.isBlank(0..<file.size) else { throw .broken("it holds nothing but zeros") }
        let length = try LengthCheck.length(file)
        if let length, file.size < length { throw .cutShort }
        return FrameFile(
            format: .other(name), proof: length == nil ? .none : .length, size: nil, bitsPerChannel: nil,
            isFloat: false,
            byteCount: Int64(file.size))
    }
}
