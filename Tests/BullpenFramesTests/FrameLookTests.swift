import BullpenCore
import BullpenFrames
import CoreGraphics
import Foundation
import Testing

@Suite("Looking at a picture")
final class FrameLookTests {
    private let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func look(_ data: Data, _ name: String) throws -> FrameLook? {
        let file = folder.appending(path: name)
        try data.write(to: file)
        return FrameLook.read(file)
    }
    private func plain(
        _ width: Int, _ height: Int, bits: Int, isFloat: Bool, _ color: [CGFloat], dot: Bool = false
    )
        -> CGImage
    {
        let space = CGColorSpace(name: isFloat ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)!
        var info = CGImageAlphaInfo.premultipliedLast.rawValue
        if isFloat { info |= CGBitmapInfo.floatComponents.rawValue }
        if bits == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: space,
            bitmapInfo: info)!
        context.setFillColor(red: color[0], green: color[1], blue: color[2], alpha: color[3])
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if dot {
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: width - 2, y: 0, width: 1, height: 1))
        }
        return context.makeImage()!
    }

    @Test(
        "One color and an empty picture are told apart, and one other pixel is enough to be neither",
        arguments: [
            ("png", "public.png", 8, false), ("png", "public.png", 16, false),
            ("tiff", "public.tiff", 8, false),
            ("tiff", "public.tiff", 16, false), ("exr", "com.ilm.openexr-image", 16, true),
        ])
    func flat(_ name: String, _ type: String, _ bits: Int, _ isFloat: Bool) throws {
        func made(_ color: [CGFloat], dot: Bool = false) throws -> FrameLook {
            let image = plain(301, 170, bits: bits, isFloat: isFloat, color, dot: dot)
            return try #require(try look(SystemImage.data(image, as: type), "x.\(name)"))
        }
        let black = try made([0, 0, 0, 1])
        #expect(
            black.flat == .oneColor && black.brightness < 0.01 && black.width == 301 && black.height == 170)
        #expect(try made([0.2, 0.5, 0.1, 1]).flat == .oneColor)
        #expect(try made([0, 0, 0, 1], dot: true).flat == nil)
        #expect(try made([0, 0, 0, 0]).flat == .transparent)
        #expect(try made([0, 0, 0, 0], dot: true).flat == nil)
        let white = try made([1, 1, 1, 1])
        #expect(white.brightness > 0.98 && white.change(from: black) > 0.98 && white.change(from: white) == 0)
    }

    @Test("A picture is seen the same in every format, and what isn't a picture isn't seen at all")
    func formats() throws {
        let image = SystemImage.make(width: 640, height: 360, bits: 8)
        let png = try #require(try look(SystemImage.data(image, as: "public.png"), "a.png"))
        let jpeg = try #require(try look(SystemImage.data(image, as: "public.jpeg"), "a.jpg"))
        let tiff = try #require(try look(SystemImage.data(image, as: "public.tiff"), "a.tif"))
        #expect(png.flat == nil && tiff == png && jpeg.change(from: png) < 0.02)
        #expect(png.small.count == 32 * 18 * 3)
        #expect(try look(Data("no picture".utf8), "a.txt") == nil)
        #expect(FrameLook.read(folder.appending(path: "none.png")) == nil)
    }
}
