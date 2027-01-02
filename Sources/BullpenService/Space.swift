import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation

/// The room that frames take, and the way to the Trash for old ones.
///
/// Nothing goes there only because of its name. The contents have to be the ones that this job rendered.
struct Space: Sendable {
    let store: Store
    /// Returns where the file is in the Trash. Tests have a Trash of their own.
    var moveToTrash: @Sendable (URL) throws -> URL? = {
        var place: NSURL?
        try FileManager.default.trashItem(at: $0, resultingItemURL: &place)
        return place as URL?
    }

    private static func folder(of job: JobRecord) -> String? { job.findings.folder ?? job.request.folder }

    // MARK: How much there is

    /// - Parameter free: What is free on the drive, for tests.
    func list(keep: Int64, free: Int64? = nil) async throws -> SpaceAsk.Answer {
        let sums = Dictionary(uniqueKeysWithValues: try store.space().map { ($0.job, $0) })
        let old = try store.replaced().reduce(into: [:]) { $0[$1.job, default: 0] += $1.bytes }
        let entries = try Set(sums.keys).union(old.keys).sorted().compactMap { id -> SpaceAsk.Entry? in
            guard let job = try store.job(id), let folder = Self.folder(of: job) else { return nil }
            return .init(
                job: id, name: job.request.name, folder: folder, frames: sums[id]?.frames ?? 0,
                bytes: sums[id]?.bytes ?? 0, replacedBytes: old[id].flatMap { $0 > 0 ? $0 : nil },
                endedAt: job.state.hasEnded ? job.endedAt : nil)
        }
        var answer = SpaceAsk.Answer(
            jobs: entries.sorted {
                ($0.bytes + ($0.replacedBytes ?? 0), $1.job) > ($1.bytes + ($1.replacedBytes ?? 0), $0.job)
            })
        // The one that runs, or else the one that ended last.
        let last = entries.filter { $0.bytes > 0 }.max {
            ($0.endedAt ?? .distantFuture, $0.job) < ($1.endedAt ?? .distantFuture, $1.job)
        }
        guard let last, let sum = sums[last.job], sum.framesWithSize > 0 else { return answer }
        let place = URL(filePath: last.folder, directoryHint: .isDirectory)
        // If the drive is away, the answer says nothing about it.
        let found = await DriveWork.shared.run(in: place, patience: .seconds(3), wait: .init()) {
            try OutputFolder.look(place)
        }
        guard let drive = try? found?.get() else { return answer }
        let room = free ?? drive.freeBytes
        (answer.freeBytes, answer.totalBytes) = (room, drive.bytes)
        answer.framesThatFit = Int(max(0, room - keep) / max(1, sum.bytes / Int64(sum.framesWithSize)))
        return answer
    }

    // MARK: To the Trash

    private enum Step: Sendable {
        case moved(Int64)
        case kept, gone
    }
    /// The folder on its drive. Drives often give their top folder the same number.
    private struct Home: Equatable {
        var volume: String
        var number: UInt64
        init(_ place: URL, on volume: OutputFolder.Volume? = nil) throws {
            self.volume = try OutputFolder.look(place, on: volume).volume.id
            number = try FramePlacer(output: place).folderNumber()
        }
    }

    /// - Parameter date: Only versions that were replaced before.
    func trash(
        _ job: JobRecord, onlyReplaced: Bool, before date: Date = .distantFuture
    ) async throws -> TrashAsk.Answer {
        guard job.state.hasEnded else {
            throw Problem(.notPossibleNow, "\(job.request.name) hasn't ended, so its frames can't be moved")
        }
        guard let folder = Self.folder(of: job) else {
            throw Problem(.notPossibleNow, "\(job.request.name) has no frames")
        }
        if !onlyReplaced, case let left = try store.copiesLeft(of: job.id), left > 0 {
            throw Problem(
                .notPossibleNow,
                "\(Words.count(left, "frame")) of \(job.request.name) haven't been copied yet, so they can't be moved"
            )
        }
        var versions = try store.replaced().filter { $0.job == job.id && $0.at < date }
        let place = URL(filePath: folder, directoryHint: .isDirectory)
        let volume = job.findings.folder == folder ? job.findings.volume : nil
        let home = try await work(in: place) { [store] _ in
            let home = try Home(place, on: volume)
            // A move that was cut off would bring a frame back later, when nobody expects it any more. If only replaced
            // versions go, everything else stays as it is.
            if !onlyReplaced, job.findings.unfinished?.isEmpty == false {
                _ = try? FramePlacer(output: place).recover { _ in false }
                try JobRun.settle(job.id, in: store, FramePlacer(output: place))
            }
            return home
        }.get()
        /// Before anything is forgotten. A drive that went away looks as if every file were gone.
        @Sendable func checkFolder() throws {
            guard (try? Home(place)) == home else {
                throw Problem(
                    .notPossibleNow,
                    "\(place.lastPathComponent) isn't there any more, so nothing else was moved"
                )
            }
        }

        var answer = TrashAsk.Answer(frames: 0, bytes: 0, framesKept: 0)
        defer {
            if answer.bytes > 0 {
                let what = onlyReplaced ? "Replaced versions" : Words.count(answer.frames, "frame")
                store.note(
                    .changed, "\(what) moved to the Trash, \(Words.disk(answer.bytes))", for: job.id,
                    at: Date())
            }
        }
        func why(_ error: any Error) throws -> String {
            if let problem = error as? Problem { throw problem }
            // The drive has no Trash, so the other frames can't be moved there either.
            if (error as? CocoaError)?.code == .featureUnsupported {
                throw Problem(.notPossibleNow, "The drive with \(place.lastPathComponent) has no Trash")
            }
            return (error as? PlacementProblem)?.description ?? error.localizedDescription
        }
        let frames = onlyReplaced ? [] : try store.frames(of: job.id)
        for frame in frames where frame.state == .done && !frame.files.isEmpty {
            let step = try await work(in: place) { commit in
                guard !FrameStamp.areGone(frame.files, in: place) else {
                    try checkFolder()
                    try store.forgetFiles(of: frame)
                    return Step.gone
                }
                // Another job may have rendered the very same picture there, at this moment even. Then the file was saved
                // at another time, so that is looked at once more right before the move.
                func isOurs() -> Bool {
                    frame.stamp != nil && FrameStamp.of(frame.files, in: place) == frame.stamp
                }
                guard isOurs(), let digest = frame.digest,
                    (try? FrameDigest.of(frame.files, in: place)) == digest, isOurs()
                else { return .kept }
                try commit()
                let bytes = try moveAll(frame.files, in: place)
                // On record at once, whatever happens to the next one.
                try store.forgetFiles(of: frame)
                return .moved(bytes)
            }
            switch step {
            case .success(.moved(let bytes)):
                (answer.frames, answer.bytes) = (answer.frames + 1, answer.bytes + bytes)
            case .success(.kept): answer.framesKept += 1
            case .success(.gone): break
            case .failure(let error):
                (answer.framesKept, answer.reason) = (answer.framesKept + 1, try why(error))
            }
        }
        if !onlyReplaced { versions = try store.replaced().filter { $0.job == job.id && $0.at < date } }
        guard !versions.isEmpty else { return answer }
        func list() async throws -> [String: [ReplacedFrames]] {
            let all = try await work(in: place) { _ in
                try checkFolder()
                let all = try ReplacedFrames.all(in: place)
                try checkFolder()
                return all
            }.get()
            return Dictionary(grouping: all, by: \.id)
        }
        let names = try await list()
        var missing: [Store.Replaced] = []
        for version in versions {
            let name = names[version.name]?.first { version.isAbout($0) }?.name
            let step = try await work(in: place) { commit in
                guard let name, let old = try ReplacedFrames.read(name, in: place) else { return Step.gone }
                let kept = ReplacedFrames.folder(of: old, in: place)
                guard try !ReplacedFrames.isNeeded(old, in: place),
                    (try? FrameDigest.of(old.files, in: kept)) == version.digest
                else { return .kept }
                try commit()
                // Their folder is Bullpen's own, so only the pictures go to the Trash.
                let bytes = try moveAll(old.files, in: kept)
                try store.forget(version)
                try? ReplacedFrames.delete(old.name, in: place)
                return .moved(bytes)
            }
            switch step {
            case .success(.moved(let bytes)): answer.bytes += bytes
            case .success(.kept):
                answer.reason = answer.reason ?? "A previous version has changed since it was saved"
            case .success(.gone): missing.append(version)
            case .failure(let error): answer.reason = try why(error)
            }
        }
        if !missing.isEmpty {
            // Somebody may have taken them away. Looked at twice, because a drive can be gone for just a moment.
            let now = try await list()
            for version in missing where now[version.name]?.contains(where: version.isAbout) != true {
                try store.forget(version)
            }
        }
        return answer
    }

    /// Works with the files of one folder, one step at a time, so that a render into the same folder gets its turn.
    private func work<Value: Sendable>(
        in place: URL, _ work: @escaping @Sendable (@Sendable () throws -> Void) throws -> Value
    ) async throws -> Result<Value, any Error> {
        let result = await DriveWork.shared.run(
            in: place, patience: .seconds(120), wait: .init(), committing: work)
        guard let result else {
            throw Problem(.notPossibleNow, "The drive with \(place.lastPathComponent) doesn't answer")
        }
        return result.mapError { error in
            (error as? FolderProblem).map { Problem(.notPossibleNow, $0.description) } ?? error
        }
    }

    /// All files of a frame or none. Returns their size.
    private func moveAll(_ files: [String], in folder: URL) throws -> Int64 {
        var (bytes, moved): (Int64, [(from: URL, to: URL?)]) = (0, [])
        do {
            for name in files {
                let file = folder.appending(path: name)
                let facts = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
                moved.append((file, try moveToTrash(file)))
                bytes += facts[.size] as? Int64 ?? 0
            }
        } catch {
            for (from, to) in moved { if let to { try? FileManager.default.moveItem(at: to, to: from) } }
            throw error
        }
        return bytes
    }
}

extension Engine {
    /// Moves replaced versions to the Trash once they are older than the owner wants to keep them.
    public func clearReplaced() async { await clearReplaced(Space(store: store)) }

    /// Tidies up the small copies of the images that scripts have named.
    public func tidyImages() { try? store.tidyImages() }

    func clearReplaced(_ space: Space) async {
        guard let days = settings.keepsReplacedDays, let all = try? store.replaced() else { return }
        let limit = clock().addingTimeInterval(-Double(days) * 86400)
        for id in Set(all.filter { $0.at < limit }.map(\.job)).sorted() {
            guard let job = try? store.job(id), (try? beginTrash(id)) != nil else { continue }
            _ = try? await space.trash(job, onlyReplaced: true, before: limit)
            endTrash(id)
        }
    }
}
