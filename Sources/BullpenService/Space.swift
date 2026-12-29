import BullpenCore
import BullpenFrames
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

    func list(free: (String) -> Int64?, keep: Int64) async throws -> SpaceAsk.Answer {
        let known = try store.space()
        let sums = Dictionary(uniqueKeysWithValues: known.map { ($0.job, $0) })
        let versions = Dictionary(grouping: try store.replaced(), by: \.job)
        let jobs = try Set(sums.keys).union(versions.keys).sorted().compactMap { try store.job($0) }
        // Several jobs may share a folder, and one drive that doesn't answer must not hold up the others.
        let folders = Dictionary(grouping: jobs) { Self.folder(of: $0) ?? "" }.filter { !$0.key.isEmpty }
        let found = await withTaskGroup(of: (String, Found).self) { group in
            for (folder, jobs) in folders {
                let hasVersions = jobs.contains { versions[$0.id] != nil }
                group.addTask { (folder, await Self.look(at: folder, hasVersions: hasVersions)) }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        var entries: [SpaceAsk.Entry] = []
        for job in jobs {
            guard let folder = Self.folder(of: job) else { continue }
            let old = (found[folder]?.replaced ?? []).filter { one in
                versions[job.id]?.contains { $0.isAbout(one, in: store) } == true
            }.reduce(0) { $0 + $1.byteCount }
            let sum = sums[job.id]
            guard (sum?.bytes ?? 0) + old > 0 else { continue }
            entries.append(
                .init(
                    job: job.id, name: job.request.name, folder: folder, frames: sum?.frames ?? 0,
                    bytes: sum?.bytes ?? 0, replacedBytes: old > 0 ? old : nil,
                    endedAt: job.state.hasEnded ? job.endedAt : nil))
        }
        var answer = SpaceAsk.Answer(
            jobs: entries.sorted {
                ($0.bytes + ($0.replacedBytes ?? 0), $1.job) > ($1.bytes + ($1.replacedBytes ?? 0), $0.job)
            })
        // The one that runs, or else the one that ended last.
        let last = entries.filter { $0.bytes > 0 }.max {
            ($0.endedAt ?? .distantFuture, $0.job) < ($1.endedAt ?? .distantFuture, $1.job)
        }
        if let last, let sum = sums[last.job], sum.framesWithSize > 0, let room = free(last.folder) {
            answer.freeBytes = room
            answer.totalBytes = found[last.folder]?.driveBytes
            answer.framesThatFit = Int(max(0, room - keep) / max(1, sum.bytes / Int64(sum.framesWithSize)))
        }
        return answer
    }

    private struct Found: Sendable {
        var replaced: [ReplacedFrames] = []
        var driveBytes: Int64?
    }

    /// Nothing if the drive is away.
    private static func look(at folder: String, hasVersions: Bool) async -> Found {
        let place = URL(filePath: folder, directoryHint: .isDirectory)
        let found = await DriveWork.shared.run(in: place, patience: .seconds(3), wait: .init()) {
            let drive = try place.resourceValues(forKeys: [.volumeTotalCapacityKey])
            return Found(
                replaced: hasVersions ? try ReplacedFrames.all(in: place) : [],
                driveBytes: drive.volumeTotalCapacity.map(Int64.init))
        }
        return (try? found?.get()) ?? Found()
    }

    // MARK: To the Trash

    func trash(_ job: JobRecord, onlyReplaced: Bool) async throws -> TrashAsk.Answer {
        guard job.state.hasEnded else {
            throw Problem(.notPossibleNow, "\(job.request.name) hasn't ended, so its frames stay")
        }
        guard let folder = Self.folder(of: job) else {
            throw Problem(.notPossibleNow, "\(job.request.name) has no frames")
        }
        if !onlyReplaced, case let left = try store.copiesLeft(of: job.id), left > 0 {
            throw Problem(
                .notPossibleNow,
                "\(Words.count(left, "frame")) of \(job.request.name) aren't copied yet, so they stay")
        }
        let place = URL(filePath: folder, directoryHint: .isDirectory)
        let volume = job.findings.folder == folder ? job.findings.volume : nil
        _ = try await work(in: place) { _ in try OutputFolder.check(place, on: volume) }

        var answer = TrashAsk.Answer(frames: 0, bytes: 0, framesKept: 0)
        defer {
            if answer.bytes > 0 {
                let what = onlyReplaced ? "Replaced versions" : Words.count(answer.frames, "frame")
                store.note(
                    .changed, "\(what) moved to the Trash, \(Words.disk(answer.bytes))", for: job.id,
                    at: Date())
            }
        }
        if !onlyReplaced {
            let newer = try store.filesOfOthers(beside: job.id)
            for frame in try store.frames(of: job.id) where frame.state == .done && !frame.files.isEmpty {
                // A later job may have rendered the very same picture, and then it is that job's frame.
                let isOurs = !frame.files.contains { newer[$0].map { $0 > frame.at } ?? false }
                let bytes = try await work(in: place) { commit in
                    guard isOurs, let digest = frame.digest,
                        (try? FrameDigest.of(frame.files, in: place)) == digest
                    else { return Int64?.none }
                    try commit()
                    let bytes = try moveAll(frame.files, in: place)
                    // On record at once, whatever happens to the next one.
                    try store.forgetFiles(of: frame.frame, job: job.id)
                    return bytes
                } failed: {
                    answer.reason = $0
                }
                answer.frames += bytes == nil ? 0 : 1
                answer.framesKept += bytes == nil ? 1 : 0
                answer.bytes += bytes ?? 0
            }
        }
        for version in try store.replaced().filter({ $0.job == job.id }) {
            let bytes = try await work(in: place) { commit in
                guard
                    let old = try ReplacedFrames.all(in: place).first(where: {
                        version.isAbout($0, in: store)
                    })
                else {
                    // Somebody took it away already.
                    try store.forget(version)
                    return Int64?.none
                }
                let kept = ReplacedFrames.folder(of: old, in: place)
                guard try !ReplacedFrames.isNeeded(old, in: place),
                    (try? FrameDigest.of(old.files, in: kept)) == version.digest
                else { return nil }
                try commit()
                // Their folder is Bullpen's own, so only the pictures go to the Trash.
                let bytes = try moveAll(old.files, in: kept)
                try store.forget(version)
                try? ReplacedFrames.delete(old.name, in: place)
                return bytes
            } failed: {
                answer.reason = $0
            }
            answer.bytes += bytes ?? 0
        }
        return answer
    }

    /// Works with the files of one folder, one step at a time, so that a render into the same folder gets its turn.
    ///
    /// - Parameter failed: Hears why this step didn't work, and then the next one is tried. Without it, everything stops.
    private func work<Value: Sendable>(
        in place: URL, _ work: @escaping @Sendable (@Sendable () throws -> Void) throws -> Value
    ) async throws -> Value {
        let result = await DriveWork.shared.run(
            in: place, patience: .seconds(120), wait: .init(), committing: work)
        guard let result else {
            throw Problem(.notPossibleNow, "The drive with \(place.lastPathComponent) doesn't answer")
        }
        do { return try result.get() } catch {
            throw Problem(
                .notPossibleNow,
                (error as? any CustomStringConvertible & Error)
                    .map { "\($0)" } ?? error.localizedDescription)
        }
    }
    private func work<Value: Sendable>(
        in place: URL, _ work: @escaping @Sendable (@Sendable () throws -> Void) throws -> Value?,
        failed: (String) -> Void
    ) async throws -> Value? {
        let result = await DriveWork.shared.run(
            in: place, patience: .seconds(120), wait: .init(), committing: work)
        guard let result else {
            throw Problem(.notPossibleNow, "The drive with \(place.lastPathComponent) doesn't answer")
        }
        do { return try result.get() } catch {
            failed(error.localizedDescription)
            return nil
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
