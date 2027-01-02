import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import BullpenPictures

@Suite("Small copies of images")
final class SmallCopyTests {
    private let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Noise, which is the hardest to make small.
    private func save(
        _ width: Int, _ height: Int, alpha: UInt8 = 255, as type: String = "public.png"
    ) throws -> String {
        var random = SystemRandomNumberGenerator()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for start in stride(from: 0, to: pixels.count, by: 4) {
            let value = UInt32.random(in: 0 ... .max, using: &random)
            for part in 0..<3 { pixels[start + part] = min(alpha, UInt8(value >> (part * 8) & 255)) }
            pixels[start + 3] = alpha
        }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let file = folder.appending(path: UUID().uuidString)
        let made = try #require(CGImageDestinationCreateWithURL(file as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(made, image, nil)
        #expect(CGImageDestinationFinalize(made))
        return file.path
    }
    private func look(_ copy: SmallCopy) throws -> (type: String, width: Int, height: Int) {
        let source = try #require(CGImageSourceCreateWithData(copy.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return (try #require(CGImageSourceGetType(source)) as String, image.width, image.height)
    }

    @Test("A large image becomes smaller, and a small one keeps its size")
    func size() throws {
        let large = try #require(SmallCopy(of: save(800, 400), side: 200, bytes: 1 << 20))
        #expect(large.width == 800 && large.height == 400)
        #expect(try look(large) == ("public.jpeg", 200, 100), "an alpha channel that is solid isn't needed")
        let small = try #require(SmallCopy(of: save(60, 30), side: 200, bytes: 1 << 20))
        #expect(try look(small) == ("public.jpeg", 60, 30))
    }

    @Test("It never takes more room than it may", arguments: [255, 100] as [UInt8])
    func limit(alpha: UInt8) throws {
        let file = try save(400, 400, alpha: alpha)
        let free = try #require(SmallCopy(of: file, side: 400, bytes: 1 << 22))
        #expect(free.data.count > 30_000)
        let tight = try #require(SmallCopy(of: file, side: 400, bytes: 20_000))
        #expect(tight.data.count <= 20_000)
        #expect(try look(tight).type == (alpha == 255 ? "public.jpeg" : "public.png"))
    }

    /// Three of the corners differ, so every way to turn or mirror it gives another picture.
    private func save(side: Int, bits: Int, as type: String) throws -> String {
        let context = try #require(
            CGContext(
                data: nil, width: 64, height: 32, bitsPerComponent: bits, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                    | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)))
        for (color, x, y) in [
            (CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), 0, 16),
            (CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1), 32, 16),
            (CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), 0, 0),
        ] {
            context.setFillColor(color)
            context.fill(CGRect(x: x, y: y, width: 32, height: 16))
        }
        let file = folder.appending(path: UUID().uuidString)
        let made = try #require(CGImageDestinationCreateWithURL(file as CFURL, type as CFString, 1, nil))
        let facts = [kCGImagePropertyOrientation: side] as CFDictionary
        CGImageDestinationAddImage(made, try #require(context.makeImage()), facts)
        #expect(CGImageDestinationFinalize(made))
        return file.path
    }
    /// The colors of the corners, from the top left in reading order.
    private func corners(_ image: CGImage) throws -> String {
        let small = try #require(PictureFile.smaller(image, side: 64, bits: 8))
        let data = try #require(small.dataProvider?.data as Data?)
        let (right, bottom) = (small.width - 4, small.height - 4)
        return [(3, 3), (right, 3), (3, bottom), (right, bottom)].map { x, y in
            let start = y * small.bytesPerRow + x * 4
            return String(zip("rgb", data[start..<start + 3]).first { $0.1 > 128 }?.0 ?? "-")
        }.joined()
    }

    @Test(
        "A photo is upright at every size, whichever way the camera was held",
        arguments: [
            (1, "rgb-"), (2, "gr-b"), (3, "-bgr"), (4, "b-rg"), (5, "rbg-"), (6, "br-g"), (7, "-gbr"),
            (8, "g-rb"),
        ])
    func upright(side: Int, expected: String) throws {
        for (type, bits) in [("public.jpeg", 8), ("public.tiff", 8), ("public.tiff", 16)] {
            let file = try save(side: side, bits: bits, as: type)
            let (width, height) = side > 4 ? (32, 64) : (64, 32)
            let whole = try #require(PictureFile.open(file))
            #expect(whole.width == width && whole.height == height && whole.bitsPerComponent == bits)
            #expect(try corners(whole) == expected, "\(type)")
            let small = try #require(PictureFile.open(file, side: 32))
            #expect(small.width == width && small.height == height)
            #expect(small.image.width == width / 2 && small.image.height == height / 2)
            #expect(try corners(small.image) == expected, "\(type)")
            #expect(try #require(PictureFile.size(file)) == (width, height))
            let copy = try #require(SmallCopy(of: file, side: 32, bytes: 1 << 20))
            #expect(copy.width == width && copy.height == height)
            #expect(try look(copy) == ("public.jpeg", width / 2, height / 2))
        }
    }

    @Test("OpenEXR works like the others, and anything else is refused")
    func formats() throws {
        let light = try #require(
            SmallCopy(of: save(40, 20, as: "com.ilm.openexr-image"), side: 20, bytes: 1 << 20))
        #expect(light.width == 40 && light.height == 20)
        #expect(try look(light) == ("public.jpeg", 20, 10))
        let text = folder.appending(path: "look.png")
        try Data("not an image".utf8).write(to: text)
        #expect(SmallCopy(of: text.path, side: 20, bytes: 1 << 20) == nil)
        #expect(SmallCopy(of: folder.path, side: 20, bytes: 1 << 20) == nil)
    }
}
