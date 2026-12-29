import CoreGraphics
import Foundation
import ImageIO

/// The way a render program shows the light of a scene, such as Blender's AgX with a look and an exposure.
///
/// Blender writes it down itself, as a picture: `steps` tiles beside each other, with red to the right, green upwards and
/// blue from tile to tile. So the colors here are its own, whatever color setup it uses.
public struct SceneLook: Sendable {
    /// The light that the first and the last step stand for, after the exposure of the scene, in stops around 1. With 64
    /// steps, one of them is 1 itself, where plain views stop at white.
    static let stops: ClosedRange<Float> = -44 / 3...19 / 3
    /// In stops. The steps move along with it, so that a dark exposure still reaches the brightest light. It stands at the
    /// end of the file's name, such as `0a1b_-2.5.png`.
    private let exposure: Float

    let steps: Int
    /// Red first, then green, then blue.
    private let colors: [SIMD4<Float>]

    /// `nil` if the file isn't such a picture.
    public init?(contentsOf file: URL) {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let name = file.deletingPathExtension().lastPathComponent
        self.init(image, exposure: name.split(separator: "_").dropFirst().last.flatMap { Float($0) } ?? 0)
    }

    init?(_ image: CGImage, exposure: Float = 0) {
        guard exposure.isFinite else { return nil }
        self.exposure = exposure
        let steps = image.height
        guard 8...128 ~= steps, image.width == steps * steps, image.bitsPerComponent == 16,
            let data = image.dataProvider?.data as Data?
        else { return nil }
        let (size, row) = (image.bitsPerPixel / 16, image.bytesPerRow)
        guard size >= 3, data.count >= row * image.height else { return nil }
        // The numbers as they are in the file. Drawing the picture could change them.
        let isLittle = image.byteOrderInfo == .order16Little
        var colors = [SIMD4<Float>](repeating: .zero, count: steps * steps * steps)
        data.withUnsafeBytes { bytes in
            for green in 0..<steps {
                for x in 0..<steps * steps {
                    let place = (steps - 1 - green) * row + x * size * 2
                    func part(_ color: Int) -> Float {
                        let raw = bytes.loadUnaligned(fromByteOffset: place + color * 2, as: UInt16.self)
                        return Float(isLittle ? UInt16(littleEndian: raw) : UInt16(bigEndian: raw)) / 65535
                    }
                    let (red, blue) = (x % steps, x / steps)
                    colors[(blue * steps + green) * steps + red] = SIMD4(part(0), part(1), part(2), 1)
                }
            }
        }
        self.steps = steps
        self.colors = colors
    }

    /// The color on screen, from 0 to 1, of some light in the scene.
    func color(of light: SIMD4<Float>) -> SIMD4<Float> {
        colors.withUnsafeBufferPointer { Self.color(light, $0, steps, exposure) }
    }

    @inline(__always)
    private static func color(
        _ light: SIMD4<Float>, _ colors: UnsafeBufferPointer<SIMD4<Float>>, _ steps: Int, _ exposure: Float
    ) -> SIMD4<Float> {
        let last = Float(steps - 1)
        @inline(__always) func place(_ value: Float) -> Float {
            guard value > 0 else { return 0 }
            let part = (log2f(value) + exposure - stops.lowerBound) / (stops.upperBound - stops.lowerBound)
            return min(last, max(0, part * last))
        }
        let (x, y, z) = (place(light.x), place(light.y), place(light.z))
        let (red, green, blue) = (min(steps - 2, Int(x)), min(steps - 2, Int(y)), min(steps - 2, Int(z)))
        let part = SIMD3(x - Float(red), y - Float(green), z - Float(blue))
        let start = (blue * steps + green) * steps + red
        // Through the tetrahedron that the color lies in, along its gray axis. Between eight corners, grays get a tint.
        let (r, g, b) = (1, steps, steps * steps)
        let (low, high) = (colors[start], colors[start + r + g + b])
        @inline(__always) func mix(
            _ first: Int, _ second: Int, _ large: Float, _ middle: Float, _ small: Float
        )
            -> SIMD4<Float>
        {
            low * (1 - large) + colors[start + first] * (large - middle) + colors[start + first + second]
                * (middle - small)
                + high * small
        }
        if part.x >= part.y {
            if part.y >= part.z { return mix(r, g, part.x, part.y, part.z) }
            return part.x >= part.z ? mix(r, b, part.x, part.z, part.y) : mix(b, r, part.z, part.x, part.y)
        }
        if part.x >= part.z { return mix(g, r, part.y, part.x, part.z) }
        return part.y >= part.z ? mix(g, b, part.y, part.z, part.x) : mix(b, g, part.z, part.y, part.x)
    }

    /// A picture of light as the render program shows it, in front of black.
    ///
    /// - Parameters:
    ///   - side: The longer side of the result, if it should be smaller than the picture.
    ///   - bits: 8 for a screen, 16 for anything that goes on to be encoded.
    public func shown(_ image: CGImage, side: Int = .max, bits: Int = 8) -> CGImage? {
        let image = Self.asStored(image)
        let part = min(1, Double(side) / Double(max(1, image.width, image.height)))
        let (width, height) = (
            max(1, Int((Double(image.width) * part).rounded())),
            max(1, Int((Double(image.height) * part).rounded()))
        )
        var light = [SIMD4<Float>](repeating: .zero, count: width * height)
        let isDrawn = light.withUnsafeMutableBytes { bytes in
            let info =
                CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
            guard
                let context = CGContext(
                    data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 32,
                    bytesPerRow: width * 16,
                    space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, bitmapInfo: info)
            else { return false }
            context.interpolationQuality = part < 1 ? .high : .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return nil }
        return bits == 16
            ? made(light, width, height, UInt16.self, CGBitmapInfo.byteOrder16Little.rawValue)
            : made(light, width, height, UInt8.self, 0)
    }

    /// The numbers of the file as they are, because the look was made for those. What the file says about its colors would
    /// change them, and so would its alpha: light in front of nothing is as bright as it is.
    private static func asStored(_ image: CGImage) -> CGImage {
        guard image.colorSpace?.model == .rgb, let data = image.dataProvider else { return image }
        let kept = image.bitmapInfo.rawValue & ~CGBitmapInfo.alphaInfoMask.rawValue
        let alpha: CGImageAlphaInfo = image.bitsPerPixel == 4 * image.bitsPerComponent ? .noneSkipLast : .none
        guard ![.first, .premultipliedFirst, .noneSkipFirst].contains(image.alphaInfo) else { return image }
        return CGImage(
            width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
            bitsPerPixel: image.bitsPerPixel, bytesPerRow: image.bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: kept | alpha.rawValue), provider: data, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent) ?? image
    }

    /// Each line writes to its own part.
    private struct Pointers<Part>: @unchecked Sendable {
        var light: UnsafeBufferPointer<SIMD4<Float>>
        var colors: UnsafeBufferPointer<SIMD4<Float>>
        var pixels: UnsafeMutablePointer<Part>
    }

    private func made<Part: FixedWidthInteger & UnsignedInteger & Sendable>(
        _ light: [SIMD4<Float>], _ width: Int, _ height: Int, _: Part.Type, _ order: UInt32
    ) -> CGImage? {
        let size = MemoryLayout<Part>.size
        let most = Float(Part.max)
        let data = NSMutableData(length: width * height * 4 * size)!
        light.withUnsafeBufferPointer { light in
            colors.withUnsafeBufferPointer { colors in
                let all = Pointers(
                    light: light, colors: colors, pixels: data.mutableBytes.assumingMemoryBound(to: Part.self)
                )
                let (steps, exposure) = (steps, exposure)
                DispatchQueue.concurrentPerform(iterations: height) { line in
                    for place in line * width..<(line + 1) * width {
                        let color = Self.color(all.light[place], all.colors, steps, exposure) * most
                        let pixel = all.pixels + place * 4
                        pixel[0] = Part(min(most, max(0, color.x.rounded())))
                        pixel[1] = Part(min(most, max(0, color.y.rounded())))
                        pixel[2] = Part(min(most, max(0, color.z.rounded())))
                        pixel[3] = Part.max
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: size * 8, bitsPerPixel: size * 32,
            bytesPerRow: width * 4 * size, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | order),
            provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
