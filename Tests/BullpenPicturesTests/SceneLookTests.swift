import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import BullpenPictures

@Suite("Light with the look of its scene")
struct SceneLookTests {
    private let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    private func save(_ image: CGImage, _ name: String, _ type: String) throws -> String {
        let file = folder.appending(path: name)
        let made = try #require(CGImageDestinationCreateWithURL(file as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(made, image, nil)
        #expect(CGImageDestinationFinalize(made))
        return file.path
    }

    /// Written the way the driver does it: red to the right, green upwards, blue from tile to tile.
    private func look(steps: Int = 64, _ color: (SIMD3<Double>) -> SIMD3<Double>) throws -> CGImage {
        let (low, high) = (Double(SceneLook.stops.lowerBound), Double(SceneLook.stops.upperBound))
        func light(_ step: Int) -> Double { exp2(low + (high - low) * Double(step) / Double(steps - 1)) }
        var values: [UInt16] = []
        for line in 0..<steps {
            for x in 0..<steps * steps {
                let color = color(SIMD3(light(x % steps), light(steps - 1 - line), light(x / steps)))
                for part in 0..<3 { values.append(UInt16(min(1, max(0, color[part])) * 65535)) }
                values.append(.max)
            }
        }
        let data = values.withUnsafeBytes { Data($0) }
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(
            CGImage(
                width: steps * steps, height: steps, bitsPerComponent: 16, bitsPerPixel: 64,
                bytesPerRow: steps * steps * 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
                ),
                provider: provider, decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent))
    }
    private func light(_ pixels: [SIMD4<Float>], width: Int) throws -> CGImage {
        let data = pixels.withUnsafeBytes { Data($0) }
        let info =
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(
            CGImage(
                width: width, height: pixels.count / width, bitsPerComponent: 32, bitsPerPixel: 128,
                bytesPerRow: width * 16, space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: info),
                provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }
    private static func values(_ image: CGImage) -> [Float] {
        let data = image.dataProvider!.data! as Data
        let (parts, row) = (image.bitsPerPixel / 16, image.bytesPerRow)
        let isLittle = image.byteOrderInfo == .order16Little
        return data.withUnsafeBytes { bytes in
            (0..<image.height * image.width * 3).map { place in
                let (y, x, color) = (place / 3 / image.width, place / 3 % image.width, place % 3)
                let raw = bytes.loadUnaligned(
                    fromByteOffset: y * row + (x * parts + color) * 2, as: UInt16.self)
                return Float(isLittle ? UInt16(littleEndian: raw) : UInt16(bigEndian: raw)) / 65535 * 255
            }
        }
    }

    @Test("Each color of the light goes through the look, and beyond its ends nothing overflows")
    func colors() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        // Swaps red and blue, and makes green half as bright, so that nothing can be mixed up.
        func shown(_ value: Double) -> Double { value / (value + 1) }
        let made = try look { SIMD3(shown($0.z), shown($0.y) / 2, shown($0.x)) }
        let look = try #require(SceneLook(made))
        for (red, green, blue) in [(0.2, 0.7, 3.0), (1.0, 1.0, 1.0), (0.01, 12.0, 0.4), (5.5, 0.03, 0.03)] {
            let color = look.color(of: SIMD4(Float(red), Float(green), Float(blue), 1))
            #expect(abs(Double(color.x) - shown(blue)) < 0.004, "\(red) \(green) \(blue)")
            #expect(abs(Double(color.y) - shown(green) / 2) < 0.004, "\(red) \(green) \(blue)")
            #expect(abs(Double(color.z) - shown(red)) < 0.004, "\(red) \(green) \(blue)")
        }
        for wild in [Float.infinity, 1e30, -5, .nan, 0] {
            let color = look.color(of: SIMD4(wild, wild, wild, 1))
            #expect(
                (0...1).contains(color.x) && (0...1).contains(color.y) && (0...1).contains(color.z), "\(wild)"
            )
        }
    }

    @Test("A file with light is shown with its look at every size, and other pictures stay as they are")
    func files() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let look = try save(
            try look { SIMD3($0.x >= 1 ? 1 : 0, 0.5, $0.z >= 1 ? 1 : 0) }, "look.png", "public.png")
        let half = (0..<64 * 32).map {
            $0 % 64 < 32 ? SIMD4<Float>(4, 4, 0.01, 1) : SIMD4<Float>(0.01, 4, 4, 1)
        }
        let exr = try save(try light(half, width: 64), "light.exr", "com.ilm.openexr-image")
        for side in [64, 16] {
            let small = try #require(PictureFile.open(exr, side: side, look: look, bits: 16))
            #expect(small.width == 64 && small.height == 32 && small.image.width == side)
            let values = Self.values(small.image)
            #expect(
                abs(values[0] - 255) < 1 && abs(values[1] - 127.5) < 1 && values[2] < 1, "\(values.prefix(3))"
            )
            let last = values.suffix(3)
            #expect(last.first! < 1 && abs(last.last! - 255) < 1)
        }
        #expect(PictureFile.open(exr, look: look)?.bitsPerComponent == 8)
        #expect(PictureFile.open(exr, look: "/none.png")?.bitmapInfo.contains(.floatComponents) == true)
        // A PNG has its view already.
        let png = try #require(PictureFile.open(look, look: look))
        #expect(png.width == 4096 && PictureFile.open(folder.path + "/none.exr") == nil)
        #expect(SceneLook(contentsOf: URL(filePath: exr)) == nil, "not every picture is a look")
    }

    /// Writes into an OpenEXR file which red, green, blue and white it means.
    private static func name(_ primaries: [Float], in file: URL) throws {
        func little(_ value: some FixedWidthInteger) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        var data = [UInt8](try Data(contentsOf: file))
        var place = 8
        func word() -> [UInt8] {
            let end = data[place...].firstIndex(of: 0)!
            defer { place = end + 1 }
            return Array(data[place..<end])
        }
        while !word().isEmpty {
            _ = word()
            place += 4 + data[place..<place + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        let added =
            Data("chromaticities\0chromaticities\0".utf8) + little(Int32(32))
            + primaries.reduce(Data()) { $0 + little($1.bitPattern) }
        // Then come the places of the lines in the file, up to the first of them.
        func number(_ place: Int) -> Int {
            data[place..<place + 8].reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        let first = number(place)
        for one in stride(from: place, to: first, by: 8) {
            data.replaceSubrange(one..<one + 8, with: little(UInt64(number(one) + added.count)))
        }
        data.insert(contentsOf: added, at: 8)
        try Data(data).write(to: file)
    }

    @Test("The numbers count that the file holds, whatever it says about its colors and its alpha")
    func numbers() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let look = try save(try look { $0 / ($0 + 1) }, "look_0.png", "public.png")
        func shown(_ name: String, _ pixel: SIMD4<Float>, named primaries: [Float]? = nil) throws -> [Float] {
            var info =
                CGImageAlphaInfo.last.rawValue | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
            if pixel.w == 1 { info = info & ~31 | CGImageAlphaInfo.noneSkipLast.rawValue }
            let data = [SIMD4<Float>](repeating: pixel, count: 64).withUnsafeBytes { Data($0) }
            let image = try #require(
                CGImage(
                    width: 8, height: 8, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: 128,
                    space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                    bitmapInfo: CGBitmapInfo(rawValue: info),
                    provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false,
                    intent: .defaultIntent))
            let exr = try save(image, name, "com.ilm.openexr-image")
            if let primaries { try Self.name(primaries, in: URL(filePath: exr)) }
            let whole = try #require(PictureFile.open(exr, look: look, bits: 16))
            let small = try #require(PictureFile.open(exr, side: 4, look: look, bits: 16)).image
            #expect(zip(Self.values(whole), Self.values(small)).allSatisfy { abs($0 - $1) < 1 })
            return Array(Self.values(whole).prefix(3))
        }
        func isRight(_ values: [Float], _ light: SIMD3<Float>) -> Bool {
            (0..<3).allSatisfy { abs(values[$0] - light[$0] / (light[$0] + 1) * 255) < 1.5 }
        }
        // Behind half a pixel of smoke, and a glow in front of nothing.
        #expect(
            isRight(
                try shown("half.exr", SIMD4(0.25, 0.5, 1, 0.5)),
                SIMD3(0.25, 0.5, 1)))
        #expect(
            isRight(
                try shown("glow.exr", SIMD4(0.25, 0.5, 1, 0)),
                SIMD3(0.25, 0.5, 1)))
        #expect(
            isRight(
                try shown(
                    "wide.exr", SIMD4(3, 0.2, 0.1, 1),
                    named: [0.713, 0.293, 0.165, 0.83, 0.128, 0.044, 0.32168, 0.33767]), SIMD3(3, 0.2, 0.1)))
    }

    @Test("Without a look, half a pixel of smoke is as bright in the small picture as in the large one")
    func alpha() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = [SIMD4<Float>](repeating: SIMD4(0.25, 0.25, 0.25, 0.5), count: 64).withUnsafeBytes {
            Data($0)
        }
        let info =
            CGImageAlphaInfo.last.rawValue | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        let image = try #require(
            CGImage(
                width: 8, height: 8, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: 128,
                space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: info),
                provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent))
        let exr = try save(image, "smoke.exr", "com.ilm.openexr-image")
        func onBlack(_ image: CGImage) -> UInt8 {
            let context = CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return context.data!.load(as: UInt8.self)
        }
        let (large, small) = (
            try #require(PictureFile.open(exr)), try #require(PictureFile.open(exr, side: 8)).image
        )
        #expect(abs(Int(onBlack(large)) - Int(onBlack(small))) <= 2, "\(onBlack(large)) \(onBlack(small))")
        #expect(onBlack(large) > 85)
    }

    @Test("With a dark exposure, the brightest light still has its own color")
    func exposure() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        // As the driver does it: each step stands for more light, by as much as the exposure takes away.
        let made = try look { $0 / ($0 + 1) }
        for (name, light, wanted) in [
            ("look_-6.png", 500.0, 500.0 / 64), ("look_2.png", 0.1, 0.4), ("look.png", 1, 1),
        ] {
            let look = try #require(SceneLook(contentsOf: URL(filePath: try save(made, name, "public.png"))))
            let color = look.color(of: SIMD4(repeating: Float(light)))
            #expect(abs(Double(color.x) - wanted / (wanted + 1)) < 0.004, "\(name)")
        }
    }

    /// `BULLPEN_BLENDER` names the program. It renders one small picture on the CPU.
    @Test(
        "Light looks as in Blender",
        .enabled(if: ProcessInfo.processInfo.environment["BULLPEN_BLENDER"] != nil))
    func blender() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let blender = Process()
        blender.executableURL = URL(filePath: ProcessInfo.processInfo.environment["BULLPEN_BLENDER"]!)
        let script = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Programs/blender/check_look.py")
        blender.arguments = ["-b", "--factory-startup", "-P", script.standardized.path, "--", folder.path]
        blender.standardOutput = FileHandle.nullDevice
        try blender.run()
        blender.waitUntilExit()
        let light = try #require(PictureFile.open(folder.path + "/light.exr"))
        for (number, exposure) in ["0", "0.7", "-0.5", "0", "-6"].enumerated() {
            let file = folder.appending(path: "look-\(number)_\(exposure).png")
            let look = try #require(SceneLook(contentsOf: file))
            let shown = try #require(look.shown(light, bits: 16))
            let blender = try #require(PictureFile.open(folder.path + "/blender-\(number).png"))
            let (ours, theirs) = (Self.values(shown), Self.values(blender))
            let off = zip(ours, theirs).map { abs($0 - $1) }
            #expect(
                off.max()! < 2.5 && off.reduce(0, +) / Float(off.count) < 0.15,
                "look \(number): \(off.max()!)")
        }
    }
}
