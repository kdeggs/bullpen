import CoreGraphics
import Foundation
import ImageIO
import Synchronization

/// Opens the pictures that render programs save.
public enum PictureFile {
    /// The whole picture. Light without a view is shown the way its scene does, if that is known.
    ///
    /// - Parameters:
    ///   - look: The picture that says how the scene shows its light. See `SceneLook`.
    ///   - bits: For light with a look: 8 for a screen, 16 for anything that goes on to be encoded.
    public static func open(_ path: String, look: String? = nil, bits: Int = 8) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, options)
        else { return nil }
        guard holdsLight(image), let look = look.flatMap(known) else {
            return CGImageSourceGetType(source) == exr ? withAlpha(image) : image
        }
        return look.shown(image, bits: bits)
    }

    /// Read from the beginning of the file, without its picture.
    public static func size(_ path: String) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil),
            let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = facts[kCGImagePropertyPixelWidth] as? Int,
            let height = facts[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    /// A smaller one, with the size of the whole picture.
    ///
    /// - Parameter side: The longer side of the result.
    public static func open(_ path: String, side: Int, look: String? = nil, bits: Int = 8)
        -> (image: CGImage, width: Int, height: Int)?
    {
        guard let source = CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil),
            let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = facts[kCGImagePropertyPixelWidth] as? Int,
            let height = facts[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        if facts[kCGImagePropertyIsFloat] as? Bool == true, let look = look.flatMap(known),
            let light = CGImageSourceCreateImageAtIndex(source, 0, nil)
        {
            return look.shown(light, side: side, bits: bits).map { ($0, width, height) }
        }
        if CGImageSourceGetType(source) == exr, let light = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return smaller(withAlpha(light), side: side, bits: bits).map { ($0, width, height) }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(side, max(width, height)),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map {
            ($0, width, height)
        }
    }

    private static var exr: CFString { "com.ilm.openexr-image" as CFString }

    private static func smaller(_ image: CGImage, side: Int, bits: Int) -> CGImage? {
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
