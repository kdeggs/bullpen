import BullpenCore
import BullpenFrames
import BullpenPrograms
import BullpenProtocol
import Foundation

/// The room that frames take, and the way to the Trash for old ones.
struct Space: Sendable {
    let store: Store
    /// Tests have a Trash of their own.
    var moveToTrash: @Sendable (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }

    private static func folder(of job: JobRecord) -> String? { job.findings.folder ?? job.request.folder }

    func list(free: (String) -> Int64?, keep: Int64) async throws -> SpaceAsk.Answer {
        var entries: [SpaceAsk.Entry] = []
        for (id, frames, bytes) in try store.space() {
            guard let job = try store.job(id), let folder = Self.folder(of: job) else { continue }
            let replaced = await replaced(of: job, in: folder).reduce(0) { $0 + $1.byteCount }
            guard bytes + replaced > 0 else { continue }
            entries.append(
                .init(
                    job: id, name: job.request.name, folder: folder, frames: frames, bytes: bytes,
                    replacedBytes: replaced > 0 ? replaced : nil,
                    endedAt: job.state.hasEnded ? job.endedAt : nil))
        }
        var answer = SpaceAsk.Answer(
            jobs: entries.sorted {
                ($0.bytes + ($0.replacedBytes ?? 0), $1.job) > ($1.bytes + ($1.replacedBytes ?? 0), $0.job)
            })
        // The one that runs, or else the one that ended last.
        let last = entries.max {
            ($0.endedAt ?? .distantFuture, $0.job) < ($1.endedAt ?? .distantFuture, $1.job)
        }
        if let last, last.frames > 0, last.bytes > 0, let room = free(last.folder) {
            answer.freeBytes = room
            answer.totalBytes =
                (try? URL(filePath: last.folder).resourceValues(forKeys: [.volumeTotalCapacityKey]))?
                .volumeTotalCapacity.map(Int64.init)
            answer.framesThatFit = Int(max(0, room - keep) / max(1, last.bytes / Int64(last.frames)))
        }
        return answer
    }

    /// Of this job only. Nothing if the drive is away.
    private func replaced(of job: JobRecord, in folder: String) async -> [ReplacedFrames] {
        let (place, mine) = (URL(filePath: folder, directoryHint: .isDirectory), "\(store.id)-job\(job.id)-")
        let found = await DriveWork.shared.run(in: place, patience: .seconds(3), wait: .init()) {
            try ReplacedFrames.all(in: place).filter { $0.id.hasPrefix(mine) }
        }
        return (try? found?.get()) ?? []
    }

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
        let mine = "\(store.id)-job\(job.id)-"
        let frames =
            onlyReplaced ? [] : try store.frames(of: job.id).filter { $0.state == .done && !$0.files.isEmpty }
        let moveToTrash = moveToTrash
        typealias Done = (frames: [Int], bytes: Int64, kept: Int)
        let result = await DriveWork.shared.run(in: place, patience: .seconds(600), wait: .init()) {
            () -> Done in
            var done: Done = ([], 0, 0)
            for frame in frames {
                let files = frame.files.map { place.appending(path: $0) }
                // Somebody may have painted over it, and then it isn't a frame of this job any more.
                guard Self.isUntouched(files, frame) else {
                    done.kept += 1
                    continue
                }
                do {
                    for file in files { try moveToTrash(file) }
                    done.frames.append(frame.frame)
                    done.bytes += frame.bytes ?? 0
                } catch { done.kept += 1 }
            }
            for old in try ReplacedFrames.all(in: place) where old.id.hasPrefix(mine) {
                // Their folder is Bullpen's own, so only the pictures go to the Trash.
                let kept = place.appending(path: ".bullpen/replaced/\(old.name)")
                for file in old.files { try moveToTrash(kept.appending(path: file)) }
                try ReplacedFrames.delete(old.name, in: place)
                done.bytes += old.byteCount
            }
            return done
        }
        guard let result else {
            throw Problem(.notPossibleNow, "The drive with \(place.lastPathComponent) doesn't answer")
        }
        let done: Done
        do { done = try result.get() } catch {
            throw Problem(
                .notPossibleNow, "The frames couldn't be moved to the Trash: \(error.localizedDescription)")
        }
        try store.forgetFiles(of: done.frames, job: job.id)
        let what = onlyReplaced ? "Replaced frames" : Words.count(done.frames.count, "frame")
        store.note(.changed, "\(what) moved to the Trash, \(Words.disk(done.bytes))", for: job.id, at: Date())
        return .init(frames: done.frames.count, bytes: done.bytes, framesKept: done.kept)
    }

    /// As large as it was, and not saved again since.
    private static func isUntouched(_ files: [URL], _ frame: FrameRecord) -> Bool {
        var bytes: Int64 = 0
        for file in files {
            guard
                let facts = try? FileManager.default.attributesOfItem(
                    atPath: file.path(percentEncoded: false)),
                let size = facts[.size] as? Int64, let saved = facts[.modificationDate] as? Date,
                saved <= frame.at.addingTimeInterval(2)
            else { return false }
            bytes += size
        }
        return frame.bytes == nil || frame.bytes == bytes
    }
}
