import BullpenPictures
import BullpenProtocol
import Foundation
import SwiftUI
import Synchronization

/// Reads frames from their files, small enough for the screen. A drive that doesn't answer holds up nothing else.
final class Pictures: Sendable {
    static let shared = Pictures()

    /// One version of one file at one size.
    struct Key: Hashable, Sendable {
        var path: String
        var at: Date
        /// The longer one of the picture, or `whole`.
        var side: Int
        /// How the scene shows its light, from the report of the job.
        var look: String?
        /// When the file was saved if it is the one that is meant. Another one is never shown in its place.
        var saved: ClosedRange<Date>?
        /// How large it was then.
        var bytes: Int64?
        /// As it is in the file, pixel for pixel.
        static let whole = Int.max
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
        /// One 4K frame takes 66 MB as it is in the file, so these last only as long as somebody shows them.
        var whole: [Key: Shown] = [:]
        struct Shown {
            weak var image: CGImage?
            var width: Int
            var height: Int
            var bytes: Int?
        }
        var underWay: [Key: Task<Read, Never>] = [:]
        /// How many views wait for each.
        var wanted: [Key: Int] = [:]

        mutating func use(_ key: Key) -> Picture? {
            guard key.side == Key.whole else { return key.side > 400 ? large.use(key) : small.use(key) }
            return whole[key].flatMap { shown in
                shown.image.map {
                    Picture(image: $0, width: shown.width, height: shown.height, bytes: shown.bytes)
                }
            }
        }
        mutating func keep(_ picture: Picture, for key: Key) {
            if key.side == Key.whole {
                whole = whole.filter { $0.value.image != nil }
                whole[key] = Shown(
                    image: picture.image, width: picture.width, height: picture.height, bytes: picture.bytes)
            } else if key.side > 400 {
                large.keep(picture, for: key)
            } else {
                small.keep(picture, for: key)
            }
        }
    }
    private enum Read: Sendable {
        case picture(Picture?)
        /// Nobody waited for it any more when its turn came.
        case dropped
    }
    private let state = Mutex(State())
    private let look: @Sendable (JobImage) -> JobImage.Original
    /// Under way. One that hangs is waited for again, and not started once more.
    private let checks = Mutex<[JobImage: Task<JobImage.Original, Never>]>([:])

    init(look: @escaping @Sendable (JobImage) -> JobImage.Original = { $0.original() }) { self.look = look }

    private let slots = Slots()
    /// One after the other, so that one which nobody waits for any more is gone before the next one is opened.
    private let wholeSlots = Slots(places: 1)
    private func slots(for key: Key) -> Slots { key.side == Key.whole ? wholeSlots : slots }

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
                if !isNew { await slots(for: key).moveUp(key) }
                if case .picture(let picture) = await task.value { return picture }
            }
            return nil
        } onCancel: {
            leave.run()
        }
    }

    private func read(_ key: Key) async -> Read {
        let read: Read = await slots(for: key).use(for: key) { [self] in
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

    /// What became of the file of an image. A drive that doesn't answer for a few seconds says nothing about it.
    func original(of image: JobImage) async -> JobImage.Original {
        let check = checks.withLock { checks in
            if let check = checks[image] { return check }
            let check = Task { [self] in
                let original = await slots.use { [look] in look(image) }
                self.checks.withLock { $0[image] = nil }
                return original
            }
            checks[image] = check
            return check
        }
        return await withCheckedContinuation { continuation in
            let waiting = Mutex<CheckedContinuation<JobImage.Original, Never>?>(continuation)
            @Sendable func answer(_ original: JobImage.Original) {
                waiting.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }?.resume(returning: original)
            }
            Task { answer(await check.value) }
            Task {
                try? await Task.sleep(for: .seconds(3))
                answer(.unknown)
            }
        }
    }

    /// When a file was saved, which tells one version of it from the next.
    static func saved(_ path: String) -> Date {
        let facts = try? FileManager.default.attributesOfItem(atPath: path)
        return facts?[.modificationDate] as? Date ?? .distantPast
    }

    /// Messages have times to the second.
    static func around(_ date: Date) -> ClosedRange<Date> {
        date.addingTimeInterval(-1)...date.addingTimeInterval(1)
    }

    /// The only frame of a job, which another job may have replaced since. An older service doesn't say when its file was
    /// saved. Then the time of the report has to do, and the clock of a server can be off a little.
    static func only(_ frame: JobReport.LatestFrame, of job: JobReport, side: Int) -> Key? {
        frame.file.map {
            .init(
                path: $0, at: frame.at, side: side, look: frame.look ?? job.look,
                saved: frame.savedAt.map(around) ?? .distantPast...frame.at.addingTimeInterval(60),
                bytes: frame.bytes)
        }
    }

    static func decode(_ key: Key) -> Picture? {
        let picture = open(key)
        // Looked at afterwards, because it can be saved again while it is read.
        if let saved = key.saved {
            guard let now = JobImage.look(at: key.path), saved.contains(now.modifiedAt),
                key.bytes ?? now.bytes == now.bytes
            else { return nil }
        }
        return picture
    }
    private static func open(_ key: Key) -> Picture? {
        let bytes = (try? URL(filePath: key.path).resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        if key.side == Key.whole {
            return PictureFile.open(key.path, look: key.look).map {
                Picture(image: $0, width: $0.width, height: $0.height, bytes: bytes)
            }
        }
        guard let found = PictureFile.open(key.path, side: key.side, look: key.look) else { return nil }
        return Picture(image: found.image, width: found.width, height: found.height, bytes: bytes)
    }
}
