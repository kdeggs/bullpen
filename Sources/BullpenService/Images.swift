import BullpenCore
import BullpenProtocol
import Foundation
import ImageIO

extension Desk {
    /// Checks what a client says about an image. The service decides itself where the copy goes.
    ///
    /// - Returns: How the name of the copy ends.
    static func check(_ ask: ImageAsk) throws -> String {
        guard ask.file.hasPrefix("/"), ask.file.utf8.count <= 4096 else {
            throw Problem(.badRequest, "Use an absolute path starting with / for the image")
        }
        guard ask.width > 0, ask.height > 0, ask.bytes >= 0 else {
            throw Problem(.badRequest, "An image has a width, a height and a size")
        }
        guard ask.copyData.count <= ImageAsk.mostBytes, let type = type(of: ask.copyData) else {
            throw Problem(
                .badRequest,
                "The copy has to be a JPEG or PNG image of up to \(ImageAsk.longestSide) pixels on its longer side and \(ImageAsk.mostBytes >> 20) MB"
            )
        }
        return type
    }

    /// `nil` unless it is a whole JPEG or PNG image that isn't too large. The size is known before it is unpacked.
    private static func type(of copy: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(copy as CFData, nil),
            let format = CGImageSourceGetType(source) as String?,
            let type = ["public.jpeg": "jpg", "public.png": "png"][format],
            let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = facts[kCGImagePropertyPixelWidth] as? Int,
            let height = facts[kCGImagePropertyPixelHeight] as? Int,
            1...ImageAsk.longestSide ~= max(width, height),
            CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil,
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return nil }
        return type
    }

    static let mostInSeries = 200

    /// Whether two jobs are tests of the same thing.
    static func isSeries(_ one: JobRecord, _ other: JobRecord) -> Bool {
        guard one.id != other.id else { return true }
        let (first, second) = (one.request, other.request)
        guard first.name.localizedCaseInsensitiveCompare(second.name) == .orderedSame else { return false }
        // The owner owns every job, and isn't one sender in that sense.
        if first.sender.isPerson == true || second.sender.isPerson == true {
            return first.sender.isPerson == second.sender.isPerson && first.directory == second.directory
        }
        return first.sender.owns(second.sender)
    }

    /// A test shows its image or its only frame. A sequence that has just finished its first frame isn't a test.
    static func hasSomethingToSee(_ job: JobReport) -> Bool {
        job.image != nil
            || job.framesDone == 1 && job.latestFrame?.file != nil && (job.framesTotal == 1 || job.hasEnded)
    }
}
