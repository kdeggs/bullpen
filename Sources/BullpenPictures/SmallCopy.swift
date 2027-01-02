import CoreGraphics
import Foundation
import ImageIO

/// A small copy of a picture, as a file that any program can show.
public struct SmallCopy: Sendable {
    /// JPEG, or PNG if something in the picture is transparent.
    public var data: Data
    /// Of the whole picture.
    public var width: Int
    public var height: Int

    /// `nil` if macOS can't open the picture.
    ///
    /// - Parameters:
    ///   - side: The longer side of the copy. A smaller picture keeps its size.
    ///   - bytes: The most that the file may take. To get there, it loses quality first and then size.
    public init?(of path: String, side: Int, bytes: Int) {
        guard let (image, width, height) = PictureFile.open(path, side: side),
            var small = PictureFile.smaller(image, side: side, bits: 8)
        else { return nil }
        (self.width, self.height) = (width, height)
        let isClear = Self.isClear(small)
        while true {
            for quality in isClear ? [1] : [0.85, 0.7, 0.5] {
                guard let data = Self.file(small, isClear ? "public.png" : "public.jpeg", quality) else {
                    return nil
                }
                if data.count <= bytes {
                    self.data = data
                    return
                }
            }
            let side = max(small.width, small.height) * 3 / 4
            guard side > 0, let less = PictureFile.smaller(small, side: side, bits: 8) else { return nil }
            small = less
        }
    }

    /// Whether any pixel lets something through. Many programs save an alpha channel that is solid everywhere.
    private static func isClear(_ image: CGImage) -> Bool {
        guard image.alphaInfo == .premultipliedLast, image.bitsPerPixel == 32,
            let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data)
        else { return false }
        for line in 0..<image.height {
            let start = bytes + line * image.bytesPerRow
            for column in 0..<image.width where start[column * 4 + 3] != .max { return true }
        }
        return false
    }

    private static func file(_ image: CGImage, _ type: String, _ quality: Double) -> Data? {
        let data = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(file, image, options)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }
}
