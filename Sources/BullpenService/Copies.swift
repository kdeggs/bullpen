import BullpenCore
import BullpenFrames
import BullpenPrograms
import Foundation

/// Copies finished frames to the second folder that a job asked for, beside the render and never in its way.
///
/// What is copied is on record, so a restart, a missing drive or a job that has ended long ago stop nothing for good.
public actor Copies {
    private let store: Store
    private let clock: @Sendable () -> Date
    private let work = DriveWork.shared
    /// What is wrong with the copies of a job, and when to look again.
    private var problems: [JobID: (text: String, until: Date)] = [:]
    private static let mostAtOnce = 20

    public init(store: Store, clock: @escaping @Sendable () -> Date = { Date() }) {
        (self.store, self.clock) = (store, clock)
    }

    public func problem(of job: JobID) -> String? { problems[job]?.text }

    /// Copies what is due. Returns whether there may be more right away.
    @discardableResult
    public func copyDue() async -> Bool {
        let now = clock()
        guard let jobs = try? store.jobsToCopy() else { return false }
        problems = problems.filter { jobs.contains($0.key) }
        var isMore = false
        for id in jobs where problems[id].map({ $0.until <= now }) ?? true {
            guard let job = try? store.job(id), let to = job.request.copyTo,
                let from = job.findings.folder ?? job.request.folder,
                let due = try? store.framesToCopy(of: id, limit: Self.mostAtOnce)
            else { continue }
            let frames = FrameCopy(from: Self.folder(from), to: Self.folder(to))
            for (frame, earlier) in due {
                // A drive that hangs holds up only its own copies. It goes on alone if it wakes up again.
                let result = await work.run(in: Self.folder(to), patience: .seconds(600), wait: .init()) {
                    // Without the drive, its folder would be made on this Mac's own disk.
                    try Self.checkDrive(of: to)
                    return try frames.copy(frame.files, digest: frame.digest, earlier: earlier)
                }
                do {
                    guard let result else {
                        throw FrameCopy.Problem.system("The drive with the folder for copies doesn't answer")
                    }
                    try store.record(copy: result.get(), of: frame.frame, job: id)
                    if problems.removeValue(forKey: id) != nil {
                        store.note(.changed, "Frames are copied again", for: id, at: clock())
                    }
                } catch {
                    let text = (error as? FrameCopy.Problem)?.description ?? error.localizedDescription
                    if problems[id]?.text != text {
                        store.note(
                            .changed, "Frame \(frame.frame) isn't copied yet. \(text)", for: id, at: clock())
                    }
                    problems[id] = (text, clock().addingTimeInterval(60))
                    break
                }
            }
            if problems[id] == nil, due.count == Self.mostAtOnce { isMore = true }
        }
        return isMore
    }

    private static func folder(_ path: String) -> URL { URL(filePath: path, directoryHint: .isDirectory) }

    private static func checkDrive(of path: String) throws {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Volumes" else { return }
        let drive = "/Volumes/\(parts[1])"
        let own = try? URL(filePath: "/").resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        let there = try? URL(filePath: drive).resolvingSymlinksInPath()
            .resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        // A link to this Mac's own disk stands in `Volumes`, too.
        let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: drive)) != nil
        guard let there, isLink || !there.isEqual(own) else {
            throw FrameCopy.Problem.system("The drive \(parts[1]) isn't connected")
        }
    }
}
