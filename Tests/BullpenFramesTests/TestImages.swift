import CoreGraphics
import Foundation
import ImageIO
import zlib

func zlibPacked(_ bytes: some Collection<UInt8>) -> [UInt8] {
    let input = Array(bytes)
    var length = compressBound(uLong(input.count))
    var output = [UInt8](repeating: 0, count: Int(length))
    precondition(compress2(&output, &length, input, uLong(input.count), 6) == Z_OK)
    return Array(output[..<Int(length)])
}

/// Images written by macOS.
enum SystemImage {
    static func make(width: Int, height: Int, bits: Int, isFloat: Bool = false) -> CGImage {
        let space = CGColorSpace(name: isFloat ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)!
        var info = CGImageAlphaInfo.premultipliedLast.rawValue
        if isFloat { info |= CGBitmapInfo.floatComponents.rawValue }
        if bits == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        if bits == 32 { info |= CGBitmapInfo.byteOrder32Little.rawValue }
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: space,
            bitmapInfo: info)!
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                context.setFillColor(
                    red: Double((x * 7 + y * 13) % 97) / 97, green: Double((x * x + y) % 89) / 89,
                    blue: Double((x * y) % 83) / 83, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 2, height: 2))
            }
        }
        return context.makeImage()!
    }

    static func data(_ image: CGImage, as type: String, _ options: [CFString: Any] = [:]) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    static func tiff(_ image: CGImage, compression: Int) -> Data {
        data(
            image, as: "public.tiff",
            [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: compression]])
    }

    /// The pixels as macOS reads them, to compare two files or to show that a file made by a test is a real image.
    static func pixels(of data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil), let pixels = image.dataProvider?.data
        else { return nil }
        return pixels as Data
    }
}

/// Writes TIFF files with the layouts that render programs use.
struct TIFFWriter {
    var width = 37
    var height = 29
    var samples = 3
    var compression = 1
    var isBig = false
    var bigEndian = false
    /// Where the directory goes. Programs that don't know the sizes in advance write it last.
    var directoryFirst = false
    var rowsPerStrip = 8
    var tile: (width: Int, height: Int)?
    var isPlanar = false

    func pixel(_ x: Int, _ y: Int, _ sample: Int) -> UInt8 {
        UInt8((x / 3 * 40 + y * 11 + sample * 70) % 251 + 1)
    }

    /// The unpacked bytes of each strip or tile.
    func parts() -> [[UInt8]] {
        var parts: [[UInt8]] = []
        for plane in 0..<(isPlanar ? samples : 1) {
            let shown = isPlanar ? plane..<plane + 1 : 0..<samples
            if let tile {
                for top in stride(from: 0, to: height, by: tile.height) {
                    for left in stride(from: 0, to: width, by: tile.width) {
                        parts.append(
                            (top..<top + tile.height).flatMap { y in
                                (left..<left + tile.width).flatMap { x in shown.map { pixel(x, y, $0) } }
                            })
                    }
                }
            } else {
                for top in stride(from: 0, to: height, by: rowsPerStrip) {
                    parts.append(
                        (top..<min(height, top + rowsPerStrip)).flatMap { y in
                            (0..<width).flatMap { x in shown.map { pixel(x, y, $0) } }
                        })
                }
            }
        }
        return parts
    }

    func data() -> Data {
        let packed = parts().map { part in
            switch compression {
            case 5: Self.lzw(part)
            case 8: zlibPacked(part)
            case 32773: Self.packBits(part)
            default: part
            }
        }
        var file = Bytes(bigEndian: bigEndian)
        file.add([UInt8](repeating: bigEndian ? 0x4D : 0x49, count: 2))
        file.add(UInt16(isBig ? 43 : 42))
        if isBig {
            file.add(UInt16(8))
            file.add(UInt16(0))
        }
        let pointer = file.data.count
        add(0, to: &file)

        var offsets: [Int] = []
        func addPixels() {
            for part in packed {
                offsets.append(file.data.count)
                file.add(part)
            }
        }
        if !directoryFirst { addPixels() }
        // Finding the positions behind a directory takes one round with placeholders.
        let start = file.data.count
        if directoryFirst {
            let length = directory(at: start, offsets: packed.map { _ in 8 }, counts: packed.map(\.count))
                .count
            var next = start + length
            for part in packed {
                offsets.append(next)
                next += part.count
            }
        }
        file.add(directory(at: start, offsets: offsets, counts: packed.map(\.count)))
        if directoryFirst { for part in packed { file.add(part) } }
        if isBig { file.set(UInt64(start), at: pointer) } else { file.set(UInt32(start), at: pointer) }
        return file.data
    }

    private func add(_ value: Int, to file: inout Bytes) {
        if isBig { file.add(UInt64(value)) } else { file.add(UInt32(value)) }
    }

    private func directory(at start: Int, offsets: [Int], counts: [Int]) -> Data {
        var fields: [(tag: Int, type: Int, values: [Int])] = [
            (256, 3, [width]), (257, 3, [height]), (258, 3, Array(repeating: 8, count: samples)),
            (259, 3, [compression]), (262, 3, [samples == 1 ? 1 : 2]), (277, 3, [samples]),
            (284, 3, [isPlanar ? 2 : 1]),
        ]
        if let tile {
            fields += [(322, 3, [tile.width]), (323, 3, [tile.height]), (324, 4, offsets), (325, 4, counts)]
        } else {
            fields += [(273, 4, offsets), (278, 3, [rowsPerStrip]), (279, 4, counts)]
        }
        fields.sort { $0.tag < $1.tag }
        var entries = Bytes(bigEndian: bigEndian)
        var extra = Bytes(bigEndian: bigEndian)
        let size = isBig ? 8 + fields.count * 20 + 8 : 2 + fields.count * 12 + 4
        if isBig { entries.add(UInt64(fields.count)) } else { entries.add(UInt16(fields.count)) }
        for field in fields {
            entries.add(UInt16(field.tag))
            entries.add(UInt16(field.type))
            add(field.values.count, to: &entries)
            var values = Bytes(bigEndian: bigEndian)
            for value in field.values {
                if field.type == 3 { values.add(UInt16(value)) } else { values.add(UInt32(value)) }
            }
            let room = isBig ? 8 : 4
            if values.data.count <= room {
                entries.add(values.data + Data(count: room - values.data.count))
            } else {
                add(start + size + extra.data.count, to: &entries)
                extra.add(values.data)
            }
        }
        add(0, to: &entries)
        return entries.data + extra.data
    }

    static func packBits(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let run = bytes[index...].prefix(128).prefix { $0 == bytes[index] }.count
            if run > 1 {
                result += [UInt8(bitPattern: Int8(1 - run)), bytes[index]]
                index += run
            } else {
                result += [0, bytes[index]]
                index += 1
            }
        }
        return result
    }

    static func lzw(_ bytes: [UInt8]) -> [UInt8] {
        var writer = BitWriter()
        var table: [[UInt8]: Int] = [:]
        var next = 0
        var width = 9
        func reset() {
            table = Dictionary(uniqueKeysWithValues: (0..<256).map { ([UInt8($0)], $0) })
            next = 258
            width = 9
        }
        reset()
        writer.add(256, width)
        var current: [UInt8] = []
        for byte in bytes {
            if table[current + [byte]] != nil {
                current.append(byte)
                continue
            }
            writer.add(table[current]!, width)
            table[current + [byte]] = next
            next += 1
            if next == 1 << width { width += 1 }
            if next == 4094 {
                writer.add(256, 12)
                reset()
            }
            current = [byte]
        }
        writer.add(table[current]!, width)
        next += 1
        if next == 1 << width { width += 1 }
        writer.add(257, width)
        return writer.bytes
    }
}
