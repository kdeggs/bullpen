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

    /// `nil` if it can't be read, or if nobody waits for it any more.
    func picture(_ key: Key) async -> Picture? {
        if let known = known(key) { return known }
        // Whoever goes through many frames quickly wants to see the last one, and not all in between.
        guard (try? await Task.sleep(for: .milliseconds(30))) != nil else { return nil }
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

    private static func read(_ key: Key) async -> Picture? { await slots.use { decode(key) } }
    private static let slots = Slots()

    /// Few pictures at a time, because a large one takes much memory while it is read. The one asked for last goes first.
    actor Slots {
        private var free: Int
        private let patience: Duration
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(places: Int = 6, patience: Duration = .seconds(5)) { (free, self.patience) = (places, patience) }

        func use<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
            if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
            let leave = Leave { [weak self] in await self?.leave() }
            // A drive may take forever, and that must not hold up the pictures from others.
            let patience = patience
            Task {
                try? await Task.sleep(for: patience)
                leave.once()
            }
            let value = await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: work()) }
            }
            leave.once()
            return value
        }
        private func leave() {
            if let next = waiting.popLast() { next.resume() } else { free += 1 }
        }
    }
    private final class Leave: Sendable {
        private let isDone = Mutex(false)
        private let work: @Sendable () async -> Void
        init(_ work: @escaping @Sendable () async -> Void) { self.work = work }
        func once() {
            let isFirst = isDone.withLock { done in
                defer { done = true }
                return !done
            }
            if isFirst { Task { await work() } }
        }
    }

    /// The picture as it is in the file, pixel for pixel. One 4K frame takes 66 MB, so only the last one is kept.
    func full(_ path: String, _ at: Date) async -> CGImage? {
        // The large view and the small one beside it want the same picture at the same moment.
        let task = last.withLock { last in
            if let last, last.path == path, last.at == at { return last.image }
            let task = Task { await Self.slots.use { Self.open(path) } }
            last = (path, at, task)
            return task
        }
        let image = await task.value
        // It may be there the next time.
        if image == nil { last.withLock { if $0?.path == path, $0?.at == at { $0 = nil } } }
        return image
    }
    private let last = Mutex<(path: String, at: Date, image: Task<CGImage?, Never>)?>(nil)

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
