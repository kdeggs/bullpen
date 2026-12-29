import BullpenCore
import CoreGraphics
import Foundation
import ImageIO

extension FrameLook {
    /// Looks at every pixel of a picture. `nil` if macOS can't open the format.
    ///
    /// It takes about as long as opening the picture, so call this away from anything that must stay quick.
    public static func read(_ url: URL) -> FrameLook? {
        autoreleasepool {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                let image = CGImageSourceCreateImageAtIndex(source, 0, options)
            else { return nil }
            return FrameLook(image)
        }
    }

    init?(_ image: CGImage) {
        let (columns, rows) = (Self.columns, Self.rows)
        var points = [UInt8](repeating: 0, count: columns * rows * 4)
        let isDrawn = points.withUnsafeMutableBytes { bytes in
            guard
                let context = CGContext(
                    data: bytes.baseAddress, width: columns, height: rows, bitsPerComponent: 8,
                    bytesPerRow: columns * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            return true
        }
        guard isDrawn else { return nil }
        var (small, light) = (Data(capacity: columns * rows * 3), 0.0)
        for start in stride(from: 0, to: points.count, by: 4) {
            let (red, green, blue) = (points[start], points[start + 1], points[start + 2])
            small.append(contentsOf: [red, green, blue])
            light += 0.2126 * Double(red) + 0.7152 * Double(green) + 0.0722 * Double(blue)
        }
        self.init(
            width: image.width, height: image.height, flat: Self.flat(image),
            brightness: light / Double(columns * rows) / 255, small: small)
    }

    /// Compares every pixel with the first one. Nearly every picture is done after a few.
    private static func flat(_ image: CGImage) -> Flat? {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return nil }
        let (size, row) = (image.bitsPerPixel / 8, image.bytesPerRow)
        let used = size * image.width
        guard size > 0, image.bitsPerPixel % 8 == 0, CFDataGetLength(data) >= row * (image.height - 1) + used
        else {
            return nil
        }
        for line in 0..<image.height {
            let start = bytes + line * row
            // Each pixel equals the one before, and each line begins like the first.
            guard memcmp(start, bytes, size) == 0,
                used == size || memcmp(start, start + size, used - size) == 0
            else { return isClear(image, bytes, size) ? .transparent : nil }
        }
        return isClearPixel(image, bytes, size) == true ? .transparent : .oneColor
    }

    /// Whether every pixel is fully transparent, whatever its color.
    private static func isClear(_ image: CGImage, _ bytes: UnsafePointer<UInt8>, _ size: Int) -> Bool {
        guard isClearPixel(image, bytes, size) == true else { return false }
        for line in 0..<image.height {
            for column in 0..<image.width {
                let pixel = bytes + line * image.bytesPerRow + column * size
                if isClearPixel(image, pixel, size) != true { return false }
            }
        }
        return true
    }

    /// `nil` if the picture has no transparency.
    private static func isClearPixel(_ image: CGImage, _ pixel: UnsafePointer<UInt8>, _ size: Int) -> Bool? {
        let part = image.bitsPerComponent / 8
        guard part > 0 else { return nil }
        // Some formats store the bytes of a pixel in the other direction.
        let isTurned = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little && part == 1
        let place: Int
        switch image.alphaInfo {
        case .last, .premultipliedLast: place = isTurned ? 0 : size - part
        case .first, .premultipliedFirst: place = isTurned ? size - part : 0
        default: return nil
        }
        return (0..<part).allSatisfy { pixel[place + $0] == 0 }
    }
}
