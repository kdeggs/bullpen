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

    /// The ones used last, as many as fit.
    struct Cache {
        /// In bytes.
        let limit: Int
        private var known: [Key: Picture] = [:]
        /// The one used last is at the end.
        private var order: [Key] = []
        private var bytes = 0
        init(limit: Int) { self.limit = limit }

        mutating func use(_ key: Key) -> Picture? {
            guard let picture = known[key] else { return nil }
            if order.last != key, let place = order.lastIndex(of: key) {
                order.append(order.remove(at: place))
            }
            return picture
        }
        mutating func keep(_ picture: Picture, for key: Key) {
            guard use(key) == nil else { return }
            known[key] = picture
            order.append(key)
            bytes += picture.memory
            while bytes > limit, order.count > 1 {
                bytes -= known.removeValue(forKey: order.removeFirst())?.memory ?? 0
            }
        }
    }

    private struct State {
        /// A frame as large as the window takes 15 to 30 MB, and a small one 50 KB. They are kept apart, because a small one
        /// stands in while the large one loads, and a few large ones would push out all of them.
        var large = Cache(limit: 150_000_000)
        var small = Cache(limit: 40_000_000)
        var underWay: [Key: Task<Read, Never>] = [:]
        /// How many views wait for each.
        var wanted: [Key: Int] = [:]

        mutating func use(_ key: Key) -> Picture? { key.side > 400 ? large.use(key) : small.use(key) }
        mutating func keep(_ picture: Picture, for key: Key) {
            if key.side > 400 { large.keep(picture, for: key) } else { small.keep(picture, for: key) }
        }
    }
    private enum Read: Sendable {
        case picture(Picture?)
        /// Nobody waited for it any more when its turn came.
        case dropped
    }
    private let state = Mutex(State())
    private let slots = Slots()

    func known(_ key: Key) -> Picture? { state.withLock { $0.use(key) } }

    /// `nil` if it can't be read, or if nobody waits for it any more.
    func picture(_ key: Key) async -> Picture? {
        if let known = known(key) { return known }
        // Whoever goes through many frames quickly wants to see the last one, and not all in between.
        guard (try? await Task.sleep(for: .milliseconds(30))) != nil else { return nil }
        state.withLock { $0.wanted[key, default: 0] += 1 }
        let leave = Once { [self] in state.withLock { $0.wanted[key]! -= 1 } }
        defer { leave.run() }
        return await withTaskCancellationHandler {
            while !Task.isCancelled {
                if let known = known(key) { return known }
                let (task, isNew) = state.withLock { state in
                    if let task = state.underWay[key] { return (task, false) }
                    let task = Task { await read(key) }
                    state.underWay[key] = task
                    return (task, true)
                }
                // It may stand far back in line from the last time somebody wanted it.
                if !isNew { await slots.moveUp(key) }
                if case .picture(let picture) = await task.value { return picture }
            }
            return nil
        } onCancel: {
            leave.run()
        }
    }

    private func read(_ key: Key) async -> Read {
        let read: Read = await slots.use(for: key) { [self] in
            guard state.withLock({ $0.wanted[key] ?? 0 > 0 }) else { return .dropped }
            return .picture(Self.decode(key))
        }
        state.withLock { state in
            state.underWay[key] = nil
            if state.wanted[key] == 0 { state.wanted[key] = nil }
            if case .picture(let picture?) = read { state.keep(picture, for: key) }
        }
        return read
    }

    /// Few pictures at a time, because a large one takes much memory while it is read. The one asked for last goes first.
    actor Slots {
        private var free: Int
        private let patience: Duration
        private var waiting: [(key: AnyHashable?, go: CheckedContinuation<Void, Never>)] = []
        var waitingCount: Int { waiting.count }

        init(places: Int = 6, patience: Duration = .seconds(5)) { (free, self.patience) = (places, patience) }

        func use<Value: Sendable>(
            for key: (any Hashable & Sendable)? = nil, _ work: @escaping @Sendable () -> Value
        ) async -> Value {
            if free > 0 {
                free -= 1
            } else {
                await withCheckedContinuation { waiting.append((key.map { AnyHashable($0) }, $0)) }
            }
            let leave = Once { [weak self] in Task { await self?.leave() } }
            // A drive may take forever, and that must not hold up the pictures from others.
            let patience = patience
            Task {
                try? await Task.sleep(for: patience)
                leave.run()
            }
            let value = await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: work()) }
            }
            leave.run()
            return value
        }
        func moveUp(_ key: some Hashable) {
            guard let place = waiting.lastIndex(where: { $0.key == AnyHashable(key) }) else { return }
            waiting.append(waiting.remove(at: place))
        }
        private func leave() {
            if let next = waiting.popLast() { next.go.resume() } else { free += 1 }
        }
    }
    private final class Once: Sendable {
        private let isDone = Mutex(false)
        private let work: @Sendable () -> Void
        init(_ work: @escaping @Sendable () -> Void) { self.work = work }
        func run() {
            let isFirst = isDone.withLock { done in
                defer { done = true }
                return !done
            }
            if isFirst { work() }
        }
    }

    /// The picture as it is in the file, pixel for pixel. One 4K frame takes 66 MB, so only the last one is kept.
    func full(_ path: String, _ at: Date) async -> CGImage? {
        // The large view and the small one beside it want the same picture at the same moment.
        let task = last.withLock { last in
            if let last, last.path == path, last.at == at { return last.image }
            let task = Task { await slots.use { Self.open(path) } }
            last = (path, at, task)
            return task
        }
        let image = await task.value
        // It may be there the next time.
        if image == nil { last.withLock { if $0?.path == path, $0?.at == at { $0 = nil } } }
        return image
    }
    private let last = Mutex<(path: String, at: Date, image: Task<CGImage?, Never>)?>(nil)

    /// When a file was saved, which tells one version of it from the next.
    static func saved(_ path: String) -> Date {
        let facts = try? FileManager.default.attributesOfItem(atPath: path)
        return facts?[.modificationDate] as? Date ?? .distantPast
    }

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
