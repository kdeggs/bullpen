import Foundation
import ImageIO
import SwiftUI
import Synchronization

/// Reads frames from their files, small enough for the screen. A drive that doesn't answer holds up nothing else.
final class Pictures: Sendable {
    static let shared = Pictures()

    /// One version of one file at one size.
    struct Key: Hashable, Sendable {
        var path: String
        var at: Date
        var side: Int
    }
    struct Picture: Sendable {
        var image: CGImage
        /// Of the file.
        var width: Int
        var height: Int
        var bytes: Int?
        fileprivate var memory: Int { image.bytesPerRow * image.height }
    }

    private struct State {
        var known: [Key: Picture] = [:]
        var order: [Key] = []
        var underWay: [Key: Task<Picture?, Never>] = [:]
    }
    private let state = Mutex(State())
    /// A frame as large as the window takes about 15 MB, and a small one 50 KB.
    private static let mostBytes = 100_000_000

    func known(_ key: Key) -> Picture? { state.withLock { $0.known[key] } }

    func picture(_ key: Key) async -> Picture? {
        let (known, task) = state.withLock { state -> (Picture?, Task<Picture?, Never>?) in
            if let known = state.known[key] { return (known, nil) }
            if let task = state.underWay[key] { return (nil, task) }
            let task = Task { await Self.read(key) }
            state.underWay[key] = task
            return (nil, task)
        }
        if let known { return known }
        let picture = await task?.value
        state.withLock { state in
            state.underWay[key] = nil
            guard let picture, state.known[key] == nil else { return }
            state.known[key] = picture
            state.order.append(key)
            var bytes = state.known.values.reduce(0) { $0 + $1.memory }
            while bytes > Self.mostBytes, state.order.count > 1 {
                bytes -= state.known.removeValue(forKey: state.order.removeFirst())?.memory ?? 0
            }
        }
        return picture
    }

    private static func read(_ key: Key) async -> Picture? {
        await withCheckedContinuation { continuation in
            // A thread of its own, because a drive may take forever.
            Thread.detachNewThread { continuation.resume(returning: decode(key)) }
        }
    }

    /// The picture as it is in the file, pixel for pixel. One 4K frame takes 66 MB, so only the last one is kept.
    func full(_ path: String, _ at: Date) async -> CGImage? {
        if let known = last.withLock({ $0 }), known.path == path, known.at == at { return known.image }
        let image: CGImage? = await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: Self.open(path)) }
        }
        if let image { last.withLock { $0 = (path, at, image) } }
        return image
    }
    private let last = Mutex<(path: String, at: Date, image: CGImage)?>(nil)

    static func open(_ path: String) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, options) }
    }

    static func decode(_ key: Key) -> Picture? {
        let url = URL(filePath: key.path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = facts[kCGImagePropertyPixelWidth] as? Int,
            let height = facts[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(key.side, max(width, height)),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return Picture(
            image: image, width: width, height: height,
            bytes: (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize)
    }
}
