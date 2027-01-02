import CoreGraphics
import Foundation
import ImageIO
import Synchronization

/// Opens the pictures that render programs save.
public enum PictureFile {
    /// The whole picture, upright. Light without a view is shown the way its scene does, if that is known.
    ///
    /// - Parameters:
    ///   - look: The picture that says how the scene shows its light. See `SceneLook`.
    ///   - bits: For light with a look: 8 for a screen, 16 for anything that goes on to be encoded.
    public static func open(_ path: String, look: String? = nil, bits: Int = 8) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, options)
        else { return nil }
        let side = Facts(source)?.side ?? .up
        guard holdsLight(image), let look = look.flatMap(known) else {
            return upright(CGImageSourceGetType(source) == exr ? withAlpha(image) : image, side)
        }
        return look.shown(image, bits: bits).flatMap { upright($0, side) }
    }

    /// Of the upright picture. Read from the beginning of the file, without its picture.
    public static func size(_ path: String) -> (width: Int, height: Int)? {
        CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil).flatMap(Facts.init).map {
            ($0.width, $0.height)
        }
    }

    /// What a file says about its picture, without opening it.
    private struct Facts {
        /// Of the upright picture.
        var width: Int
        var height: Int
        /// Which side is up. Photos that were taken with the camera on its side are saved that way.
        var side: CGImagePropertyOrientation
        var isFloat: Bool

        init?(_ source: CGImageSource) {
            guard let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                let width = facts[kCGImagePropertyPixelWidth] as? Int,
                let height = facts[kCGImagePropertyPixelHeight] as? Int
            else { return nil }
            let number = (facts[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
            side = number.flatMap(CGImagePropertyOrientation.init) ?? .up
            (self.width, self.height) = side.isSideways ? (height, width) : (width, height)
            isFloat = facts[kCGImagePropertyIsFloat] as? Bool == true
        }
    }

    /// A smaller one, upright, with the size of the whole picture.
    ///
    /// - Parameter side: The longer side of the result.
    public static func open(_ path: String, side: Int, look: String? = nil, bits: Int = 8)
        -> (image: CGImage, width: Int, height: Int)?
    {
        guard let source = CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil),
            let facts = Facts(source)
        else { return nil }
        let (width, height) = (facts.width, facts.height)
        if facts.isFloat, let look = look.flatMap(known),
            let light = CGImageSourceCreateImageAtIndex(source, 0, nil)
        {
            return look.shown(light, side: side, bits: bits).flatMap { upright($0, facts.side) }.map {
                ($0, width, height)
            }
        }
        if CGImageSourceGetType(source) == exr, let light = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return smaller(withAlpha(light), side: side, bits: bits).flatMap { upright($0, facts.side) }.map {
                ($0, width, height)
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(side, max(width, height)),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map {
            ($0, width, height)
        }
    }

    private static var exr: CFString { "com.ilm.openexr-image" as CFString }

    static func smaller(_ image: CGImage, side: Int, bits: Int) -> CGImage? {
        let part = min(1, Double(side) / Double(max(1, image.width, image.height)))
        let (width, height) = (
            max(1, Int((Double(image.width) * part).rounded())),
            max(1, Int((Double(image.height) * part).rounded()))
        )
        let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: bits == 16 ? 16 : 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | order)
        context?.interpolationQuality = .high
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context?.makeImage()
    }

    /// Turned and mirrored so that the right side is up, without losing bits.
    private static func upright(_ image: CGImage, _ side: CGImagePropertyOrientation) -> CGImage? {
        guard side != .up else { return image }
        let (width, height) = (image.width, image.height)
        let (right, top) = (CGFloat(width), CGFloat(height))
        let turn =
            switch side {
            case .upMirrored: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: right, ty: 0)
            case .down: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: right, ty: top)
            case .downMirrored: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: top)
            case .leftMirrored: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: top, ty: right)
            case .right: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: right)
            case .rightMirrored: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
            case .left: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: top, ty: 0)
            default: CGAffineTransform.identity
            }
        let bits = holdsLight(image) ? 32 : image.bitsPerComponent > 8 ? 16 : 8
        let order =
            switch bits {
            case 32: CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            case 16: CGBitmapInfo.byteOrder16Little.rawValue
            default: UInt32(0)
            }
        let isSolid = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let alpha: CGImageAlphaInfo = isSolid ? .noneSkipLast : .premultipliedLast
        // Gray and CMYK have to become RGB here.
        let own = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
        let context = CGContext(
            data: nil, width: side.isSideways ? height : width, height: side.isSideways ? width : height,
            bitsPerComponent: bits, bytesPerRow: 0, space: own ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: alpha.rawValue | order)
        context?.interpolationQuality = .none
        context?.concatenate(turn)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context?.makeImage()
    }

    /// OpenEXR files hold light that its alpha is applied to already, and macOS says otherwise.
    private static func withAlpha(_ image: CGImage) -> CGImage {
        guard image.alphaInfo == .last, let space = image.colorSpace, let data = image.dataProvider else {
            return image
        }
        let kept = image.bitmapInfo.rawValue & ~CGBitmapInfo.alphaInfoMask.rawValue
        return CGImage(
            width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
            bitsPerPixel: image.bitsPerPixel, bytesPerRow: image.bytesPerRow, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: kept | CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: data,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent) ?? image
    }

    private static func holdsLight(_ image: CGImage) -> Bool { image.bitmapInfo.contains(.floatComponents) }

    /// Read once. A job needs the same one for every frame, and the name of the file changes with its contents.
    private static func known(_ path: String) -> SceneLook? {
        if let look = looks.withLock({ $0[path] }) { return look }
        guard let look = SceneLook(contentsOf: URL(filePath: path)) else { return nil }
        looks.withLock {
            // Each takes 4 MB.
            if $0.count >= 8 { $0 = [:] }
            $0[path] = look
        }
        return look
    }
    private static let looks = Mutex<[String: SceneLook]>([:])
}

extension CGImagePropertyOrientation {
    /// Whether the width of the file is the height of the upright picture.
    fileprivate var isSideways: Bool { [.leftMirrored, .right, .rightMirrored, .left].contains(self) }
}
