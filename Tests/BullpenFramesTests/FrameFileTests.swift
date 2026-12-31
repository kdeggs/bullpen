import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import BullpenFrames

/// A small image file and what is known about it.
struct Sample: Sendable, CustomTestStringConvertible {
    var name: String
    var format: FrameFile.Format
    var data: Data
    var proof: FrameFile.Proof
    var size = PixelSize(width: 37, height: 29)
    var bits = 8
    var isFloat = false
    /// How many bytes at the end hold pixels without a checksum, or a color profile. Zeros there can't be noticed.
    var unprotectedEnd = 0
    var testDescription: String { name }

    var fileExtension: String {
        switch format {
        case .png: "png"
        case .jpeg: "jpg"
        case .tiff: "tif"
        case .openEXR: "exr"
        case .other(let name): name
        }
    }

    static let all = png + jpeg + tiff + openEXR

    static let png: [Sample] = {
        let small = SystemImage.make(width: 37, height: 29, bits: 8)
        let deep = SystemImage.make(width: 37, height: 29, bits: 16)
        let interlaced =
            [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 1]] as [CFString: Any]
        return [
            Sample(
                name: "PNG", format: .png, data: SystemImage.data(small, as: "public.png"), proof: .checksums),
            Sample(
                name: "PNG 16-bit", format: .png, data: SystemImage.data(deep, as: "public.png"),
                proof: .checksums,
                bits: 16),
            Sample(
                name: "PNG interlaced", format: .png,
                data: SystemImage.data(small, as: "public.png", interlaced),
                proof: .checksums),
        ]
    }()

    static let jpeg: [Sample] = {
        let image = SystemImage.make(width: 37, height: 29, bits: 8)
        let progressive =
            [kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true]] as [CFString: Any]
        return [
            Sample(
                name: "JPEG", format: .jpeg, data: SystemImage.data(image, as: "public.jpeg"),
                proof: .structure),
            Sample(
                name: "JPEG progressive", format: .jpeg,
                data: SystemImage.data(image, as: "public.jpeg", progressive),
                proof: .structure),
        ]
    }()

    static let tiff: [Sample] = {
        func sample(_ name: String, _ writer: TIFFWriter, unprotected: Int = 0) -> Sample {
            Sample(
                name: "TIFF " + name, format: .tiff, data: writer.data(),
                proof: writer.compression == 8 ? .checksums : .structure, unprotectedEnd: unprotected)
        }
        let system = SystemImage.make(width: 37, height: 29, bits: 8)
        // macOS puts the color profile last. The pixels are safe without its end.
        let fromSystem = [(1, "plain"), (5, "LZW"), (8, "Deflate"), (32773, "PackBits"), (7, "JPEG")].map {
            Sample(
                name: "TIFF from macOS, \($1)", format: .tiff,
                data: SystemImage.tiff(system, compression: $0),
                proof: $0 == 8 ? .checksums : .structure, unprotectedEnd: 256)
        }
        return fromSystem + [
            sample("plain", TIFFWriter()),
            sample("LZW", TIFFWriter(compression: 5)),
            sample("LZW, one strip", TIFFWriter(compression: 5, rowsPerStrip: 29)),
            sample("Deflate", TIFFWriter(compression: 8)),
            sample("PackBits", TIFFWriter(compression: 32773)),
            sample("high byte first", TIFFWriter(compression: 5, bigEndian: true)),
            sample("BigTIFF", TIFFWriter(compression: 8, isBig: true)),
            sample("tiles", TIFFWriter(compression: 8, tile: (16, 16))),
            sample("planes", TIFFWriter(compression: 5, isPlanar: true)),
            sample("LZW, pixels last", TIFFWriter(compression: 5, directoryFirst: true)),
            sample("Deflate, pixels last", TIFFWriter(compression: 8, directoryFirst: true)),
            // Nothing in the file tells black pixels from missing ones here.
            sample("plain, pixels last", TIFFWriter(directoryFirst: true), unprotected: 37 * 29 * 3),
        ]
    }()

    static let openEXR: [Sample] = {
        func sample(
            _ name: String, _ writer: EXRWriter, _ proof: FrameFile.Proof, unprotected: Int = 0
        ) -> Sample {
            let color = writer.channels.first { ["R", "G", "B"].contains($0.name) } ?? writer.channels[0]
            return Sample(
                name: "EXR " + name, format: .openEXR, data: writer.data(), proof: proof,
                size: PixelSize(width: writer.width, height: writer.height), bits: color.bytes * 8,
                isFloat: color.kind != 0, unprotectedEnd: unprotected)
        }
        let mixed = [
            EXRWriter.Channel(name: "Layer.Combined.R"), .init(name: "Layer.Depth.Z", kind: 2),
            .init(name: "Layer.Index.X", kind: 0),
        ]
        let depth = [EXRWriter.Channel(name: "Z", kind: 2)]
        return [
            // One line of 23 pixels with 3 channels of 2 bytes.
            sample("plain", EXRWriter(), .structure, unprotected: 23 * 6),
            // Up to 127 bytes can stand on their own between two counts.
            sample("RLE", EXRWriter(width: 64, compression: 1), .structure, unprotected: 127),
            sample("ZIPS", EXRWriter(width: 64, compression: 2), .checksums),
            sample("ZIP", EXRWriter(compression: 3), .checksums),
            // The last few codes can turn into others of the same length.
            sample("PIZ", EXRWriter(width: 900, height: 1, compression: 4), .structure, unprotected: 5),
            sample(
                "PIZ tiles", EXRWriter(width: 900, height: 4, compression: 4, tile: (450, 1, 0)), .structure,
                unprotected: 5),
            sample("PXR24", EXRWriter(compression: 5), .checksums),
            sample("PXR24, mixed channels", EXRWriter(channels: mixed, compression: 5), .checksums),
            // Less than one block.
            sample("B44", EXRWriter(width: 24, height: 40, compression: 6), .structure, unprotected: 13),
            sample("B44A", EXRWriter(width: 24, height: 40, compression: 7), .structure),
            sample("DWAA", EXRWriter(channels: depth, compression: 8), .structure),
            sample("DWAB", EXRWriter(channels: depth, compression: 9), .structure),
            sample(
                "mixed channels", EXRWriter(origin: (-5, -20), channels: mixed, compression: 3), .checksums),
            sample(
                "smaller color channels",
                EXRWriter(
                    width: 24, height: 40,
                    channels: [.init(name: "BY", step: 2), .init(name: "RY", step: 2), .init(name: "Y")],
                    compression: 3), .checksums),
            sample("tiles", EXRWriter(compression: 3, tile: (16, 16, 0)), .checksums),
            sample(
                "tiles with smaller copies", EXRWriter(compression: 2, tile: (8, 8, 1)), .structure,
                unprotected: 6),
            sample(
                "tiles shrunk in each direction", EXRWriter(compression: 2, tile: (8, 8, 2)), .structure,
                unprotected: 6),
            sample("two parts", EXRWriter(compression: 3, parts: 2), .checksums),
            sample(
                "two parts with tiles", EXRWriter(compression: 3, tile: (16, 16, 0), parts: 2), .checksums),
            sample("deep", EXRWriter(width: 64, compression: 2, isDeep: true), .checksums),
            sample(
                "deep tiles", EXRWriter(compression: 1, tile: (16, 16, 0), isDeep: true), .structure,
                unprotected: 127),
        ]
    }()
}

@Suite("Reading frames")
struct FrameFileTests {
    let folder: TestFolder

    init() throws { folder = try TestFolder() }

    /// How many damaged copies of each file to try. When it is set, files are also cut at every single byte.
    private static let rounds = ProcessInfo.processInfo.environment["BULLPEN_DAMAGE"].flatMap(Int.init)

    /// Every byte near both ends, where the headers and tables are, and some in between. The last one comes first.
    private func points(in data: Data) -> [Int] {
        data.indices.filter {
            Self.rounds != nil || $0 < 60 || $0 >= data.count - 260 || $0 % 29 == 0
        }.reversed()
    }

    private func isAccepted(_ url: URL) -> Bool { (try? FrameFile.read(url)) != nil }

    @Test("A whole file is accepted, with its real size and depth", arguments: Sample.all)
    func whole(_ sample: Sample) throws {
        let frame = try FrameFile.read(try folder.write(sample.data, "frame.\(sample.fileExtension)"))
        #expect(frame.format == sample.format)
        #expect(frame.size == sample.size)
        #expect(frame.bitsPerChannel == sample.bits)
        #expect(frame.isFloat == sample.isFloat)
        #expect(frame.proof == sample.proof)
        #expect(frame.byteCount == Int64(sample.data.count))
    }

    @Test("A file cut short anywhere is refused", arguments: Sample.all)
    func cutShort(_ sample: Sample) throws {
        let url = try folder.write(sample.data, "frame.\(sample.fileExtension)")
        var accepted: [Int] = []
        for length in points(in: sample.data) {
            try #require(truncate(url.path, off_t(length)) == 0)
            if isAccepted(url) { accepted.append(length) }
        }
        #expect(accepted == [])
    }

    @Test(
        "A file whose end turned to zeros is refused, up to pixels that nothing protects",
        arguments: Sample.all)
    func blankEnd(_ sample: Sample) throws {
        let url = try folder.write(sample.data, "frame.\(sample.fileExtension)")
        let file = try FileHandle(forUpdating: url)
        var accepted: [Int] = []
        var end = sample.data.count
        for start in points(in: sample.data) {
            try file.seek(toOffset: UInt64(start))
            try file.write(contentsOf: Data(count: end - start))
            end = start
            // The first zero may have replaced a zero, and with it nothing at all.
            guard sample.data[start] != 0 else { continue }
            if isAccepted(url) { accepted.append(sample.data.count - start) }
        }
        #expect(
            accepted.allSatisfy { $0 <= sample.unprotectedEnd }, "accepted with this many zeros: \(accepted)")
    }

    @Test("Zeros in pixels without a checksum pass, and the result says how much was proven")
    func limitOfPlainPixels() throws {
        var data = TIFFWriter(directoryFirst: true).data()
        data.resetBytes(in: (data.count - 100)..<data.count)
        #expect(try FrameFile.read(try folder.write(data, "frame.tif")).proof == .structure)
    }

    @Test("Any changed byte in a PNG is noticed")
    func pngChecksums() throws {
        let data = Sample.png[1].data
        var accepted: [Int] = []
        for index in points(in: data) {
            var changed = data
            changed[index] ^= 0x10
            if isAccepted(try folder.write(changed, "frame.png")) { accepted.append(index) }
        }
        #expect(accepted == [])
    }

    @Test("A PNG with fewer rows than its header says is refused, even if every checksum is right")
    func pngMissingRows() throws {
        func chunk(_ name: String, _ body: [UInt8]) -> [UInt8] {
            var bytes = Bytes(bigEndian: true)
            bytes.add(UInt32(body.count))
            bytes.add(Array(name.utf8) + body)
            bytes.add(checksum(Array(name.utf8) + body))
            return Array(bytes.data)
        }
        func png(rows: Int, filter: UInt8 = 0) -> Data {
            let header: [UInt8] = [0, 0, 0, 4, 0, 0, 0, 3, 8, 0, 0, 0, 0]
            let pixels: [UInt8] = (0..<rows).flatMap { _ -> [UInt8] in [filter, 1, 2, 3, 4] }
            let chunks: [[UInt8]] = [
                chunk("IHDR", header), chunk("IDAT", zlibPacked(pixels)), chunk("IEND", []),
            ]
            return Data(PNGCheck.signature + chunks.joined())
        }
        #expect(isAccepted(try folder.write(png(rows: 3), "frame.png")))
        #expect(!isAccepted(try folder.write(png(rows: 2), "frame.png")))
        #expect(!isAccepted(try folder.write(png(rows: 4), "frame.png")))
        #expect(!isAccepted(try folder.write(png(rows: 3, filter: 9), "frame.png")))
    }

    private func checksum(_ bytes: [UInt8]) -> UInt32 {
        ~bytes.reduce(~UInt32(0)) { sum, byte in
            (0..<8).reduce(sum ^ UInt32(byte)) { value, _ in value >> 1 ^ (value & 1 == 1 ? 0xEDB8_8320 : 0) }
        }
    }

    @Test("A JPEG preview inside the file doesn't stand in for the end of the image")
    func jpegPreview() throws {
        let image = Sample.jpeg[0].data
        let preview = [0xFF, 0xD8, 0xFF, 0xD9] as [UInt8]
        let segment = [0xFF, 0xE1, 0, UInt8(preview.count + 2)] + preview
        let data = image.prefix(2) + segment + image.dropFirst(2)
        #expect(isAccepted(try folder.write(data, "frame.jpg")))
        #expect(!isAccepted(try folder.write(data.dropLast(2), "frame.jpg")))
    }

    @Test("An OpenEXR file that was never closed is incomplete, even at its full length")
    func unclosedEXR() throws {
        let writer = EXRWriter(compression: 3)
        var data = writer.data()
        let table = try #require(data.firstRange(of: firstChunkPosition(in: data)))
        data.resetBytes(in: table)
        #expect(throws: FrameProblem(file: "frame.exr", kind: .cutShort)) {
            try FrameFile.read(try folder.write(data, "frame.exr"))
        }
    }

    /// The first entry of the table points right behind the table, which has one entry for each 16 lines.
    private func firstChunkPosition(in data: Data) -> Data {
        for offset in 8..<data.count - 24 {
            var expected = Bytes()
            expected.add(UInt64(offset + 24))
            if data[offset..<offset + 8] == expected.data { return expected.data }
        }
        return Data()
    }

    @Test("Lossy OpenEXR chunks with all four sections are followed to the end")
    func dwaSections() throws {
        let detail = EXRWriter.huffman((0..<500).map { $0 % 37 })
        let base = zlibPacked([UInt8](repeating: 7, count: 600))
        let runs = zlibPacked([UInt8](repeating: 9, count: 80))
        let chunk = EXRWriter.dwaChunk(
            other: (zlibPacked([UInt8](repeating: 3, count: 90)), 90), detail: (detail, 500),
            base: (base, 300),
            runs: (runs, 80))
        func check(_ chunk: [UInt8]) -> Bool {
            let result = Result { () throws(Damage) in
                let url = folder.url.appending(path: "chunk")
                guard (try? Data(chunk).write(to: url)) != nil else { throw .cutShort }
                let file = try FileBytes(path: url.path)
                return try EXRCodecs(file: file, inflater: try Inflater()).check(
                    0..<chunk.count, .dwaa, channels: [], box: .init(minX: 0, minY: 0, maxX: 9, maxY: 9),
                    expecting: 100_000)
            }
            return (try? result.get()) == .structure
        }
        #expect(check(chunk))
        for start in 90..<chunk.count where chunk[start...].contains(where: { $0 != 0 }) {
            var blank = chunk
            for index in start..<chunk.count { blank[index] = 0 }
            #expect(!check(blank), "zeros from \(start)")
        }
    }

    @Test(
        "macOS reads the test files as the same pixels, so they are real images",
        arguments: Sample.tiff.filter { !$0.name.contains("macOS") } + Sample.openEXR)
    func samplesAreReal(_ sample: Sample) throws {
        let pixels = SystemImage.pixels(of: sample.data)
        // macOS 27.0 doesn't read this kind, and 27.3 does. Bullpen's own check doesn't depend on that.
        if sample.name == "EXR two parts with tiles", #unavailable(macOS 27.3) { return }
        let reference: Data
        switch sample.name {
        // macOS doesn't read these.
        case let name where name.contains("deep") || name.contains("DWA") || name.contains("smaller color"):
            return
        case let name where name.hasPrefix("TIFF"): reference = TIFFWriter().data()
        case "EXR RLE", "EXR ZIPS": reference = EXRWriter(width: 64).data()
        case "EXR PIZ": reference = EXRWriter(width: 900, height: 1).data()
        case "EXR PIZ tiles": reference = EXRWriter(width: 900, height: 4).data()
        case "EXR B44": reference = EXRWriter(width: 24, height: 40).data()
        case "EXR B44A":
            // macOS leaves the last blocks of a chunk black if they are stored in 3 bytes. The rows before are right.
            let shown = 28 * 24 * 8
            let plain = SystemImage.pixels(of: EXRWriter(width: 24, height: 40).data())
            #expect(pixels?.prefix(shown) == plain?.prefix(shown))
            return
        case let name where name.contains("mixed"):
            #expect(pixels != nil)
            return
        default: reference = EXRWriter().data()
        }
        #expect(pixels != nil)
        #expect(pixels == SystemImage.pixels(of: reference))
    }

    @Test("Black pixels aren't mistaken for missing ones", arguments: UInt8(0)...7)
    func black(_ compression: UInt8) throws {
        let isLine = compression == 4
        let writer = EXRWriter(
            width: isLine ? 900 : 24, height: isLine ? 1 : 40, compression: compression, isBlack: true)
        #expect(isAccepted(try folder.write(writer.data(), "frame.exr")))
    }

    // MARK: Other files

    @Test("A format that can't be checked is reported as such, never as whole")
    func otherFormats() throws {
        let frame = try FrameFile.read(try folder.write(Data("sidecar".utf8), "frame.json"))
        #expect(frame.format == .other("json"))
        #expect(frame.proof == .none)
        #expect(frame.size == nil)
    }

    @Test("Empty files, blank files and files that aren't what their name says are refused")
    func notImages() throws {
        #expect(!isAccepted(try folder.write(Data(), "frame.json")))
        #expect(!isAccepted(try folder.write(Data(count: 5000), "frame.webp")))
        for name in ["png", "jpg", "jpeg", "tif", "tiff", "exr", "PNG"] {
            #expect(!isAccepted(try folder.write(Data("not an image".utf8), "frame.\(name)")))
            #expect(!isAccepted(try folder.write(Data(count: 5000), "frame.\(name)")))
        }
    }

    @Test("Problems name the file and what is wrong")
    func problems() throws {
        #expect(throws: FrameProblem(file: "gone.png", kind: .missing)) {
            try FrameFile.read(folder.url.appending(path: "gone.png"))
        }
        let short = try folder.write(Sample.png[0].data.dropLast(20), "short.png")
        #expect(throws: FrameProblem(file: "short.png", kind: .cutShort)) { try FrameFile.read(short) }
        try FileManager.default.createDirectory(
            at: folder.url.appending(path: "folder.png"), withIntermediateDirectories: true)
        #expect(!isAccepted(folder.url.appending(path: "folder.png")))
        try #require(mkfifo(folder.url.appending(path: "pipe.png").path, 0o600) == 0)
        #expect(!isAccepted(folder.url.appending(path: "pipe.png")))
    }

    // MARK: Hostile files

    @Test("Random damage never crashes the check or keeps it busy", arguments: Sample.all)
    func randomDamage(_ sample: Sample) throws {
        var numbers = SeededNumbers(state: UInt64(sample.data.count))
        let interesting: [UInt8] = [0, 1, 0x7F, 0x80, 0xFF]
        let clock = ContinuousClock()
        for _ in 0..<(Self.rounds ?? 40) {
            var data = sample.data
            // The headers at both ends hold the sizes and positions.
            for _ in 0..<Int.random(in: 1...6, using: &numbers) {
                let nearEdge = Int.random(in: 0..<min(400, data.count), using: &numbers)
                let index =
                    [nearEdge, data.count - 1 - nearEdge, Int.random(in: 0..<data.count, using: &numbers)]
                    .randomElement(using: &numbers)!
                for offset in 0..<[1, 2, 4, 8].randomElement(using: &numbers)!
                where index + offset < data.count {
                    data[index + offset] = interesting.randomElement(using: &numbers)!
                }
            }
            let url = try folder.write(data, "frame.\(sample.fileExtension)")
            let time = clock.measure { _ = isAccepted(url) }
            #expect(time < .seconds(5))
        }
    }

    @Test("Impossible sizes are refused without using memory or time for them")
    func impossibleSizes() throws {
        // Two billion by two billion pixels.
        var png = Sample.png[0].data
        png.replaceSubrange(16..<24, with: [0x7F, 0xFF, 0xFF, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF])
        var header = Bytes(bigEndian: true)
        header.add(checksum(Array(png[12..<29])))
        png.replaceSubrange(29..<33, with: header.data)
        #expect(!isAccepted(try folder.write(png, "frame.png")))

        var exr = EXRWriter(compression: 3).data()
        let window = try #require(exr.firstRange(of: Data("dataWindow\0box2i\0".utf8))).upperBound + 4
        var huge = Bytes()
        for edge in [Int32.min, .min, .max, .max] { huge.add(edge) }
        exr.replaceSubrange(window..<window + 16, with: huge.data)
        #expect(!isAccepted(try folder.write(exr, "frame.exr")))
    }
}

@Suite("Formats that say how long they are")
struct LengthCheckTests {
    /// The start of a file that should be `length` bytes long.
    private static func file(_ name: String, length: UInt32) -> Data {
        func little(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func big(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        var data: Data
        switch name {
        case "webp": data = Data("RIFF".utf8) + little(length - 8) + Data("WEBPVP8L".utf8)
        case "bmp": data = Data("BM".utf8) + little(length)
        case "dpx": data = Data("SDPX".utf8) + Data(repeating: 1, count: 12) + big(length)
        default: data = Data([0x80, 0x2A, 0x5F, 0xD7]) + Data(repeating: 1, count: 16) + big(length)
        }
        data += Data(repeating: 7, count: Int(length) - data.count)
        return data
    }

    @Test("A file that ends early is refused", arguments: ["webp", "bmp", "dpx", "cin"])
    func cutShort(_ format: String) throws {
        let folder = try TestFolder()
        let whole = Self.file(format, length: 300)
        try folder.write(whole, "whole.\(format)")
        #expect(try FrameFile.read(folder.url.appending(path: "whole.\(format)")).proof == .length)
        for count in [299, 40, 24] {
            try folder.write(whole.prefix(count), "short.\(format)")
            #expect(throws: FrameProblem(file: "short.\(format)", kind: .cutShort)) {
                try FrameFile.read(folder.url.appending(path: "short.\(format)"))
            }
        }
    }

    @Test("A file that doesn't know its length isn't refused")
    func unknownLength() throws {
        let folder = try TestFolder()
        var data = Self.file("dpx", length: 300)
        data.replaceSubrange(16..<20, with: Data(repeating: 0xFF, count: 4))
        try folder.write(data, "1.dpx")
        #expect(try FrameFile.read(folder.url.appending(path: "1.dpx")).proof == .none)
    }
}
