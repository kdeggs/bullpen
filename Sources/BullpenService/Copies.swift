import BullpenCore
import BullpenFrames
import BullpenPrograms
import Foundation

/// Copies finished frames to the second folder that a job asked for, beside the render and never in its way.
///
/// What is copied is on record, so a restart, a missing drive or a job that has ended long ago stop nothing for good.
public actor Copies {
    private struct Trouble {
        var text: String
        var until: Date
    }
    private let store: Store
    private let clock: @Sendable () -> Date
    private let work = DriveWork.shared
    /// What stops all copies of a job, such as a drive that is away.
    private var troubles: [JobID: Trouble] = [:]
    /// Frames that can't be copied while the others can.
    private var frameTroubles: [JobID: [Int: Trouble]] = [:]
    /// Each job on its own, so that a drive that hangs holds up nobody else.
    private var busy: [JobID: Task<Bool, Never>] = [:]
    private static let mostAtOnce = 20

    public init(store: Store, clock: @escaping @Sendable () -> Date = { Date() }) {
        (self.store, self.clock) = (store, clock)
    }

    public func problem(of job: JobID) -> String? {
        troubles[job]?.text ?? frameTroubles[job]?.min { $0.key < $1.key }?.value.text
    }

    /// Copies what is due, and waits a moment for it. Returns whether there may be more right away.
    @discardableResult
    public func copyDue() async -> Bool {
        let now = clock()
        guard let jobs = try? store.jobsToCopy() else { return false }
        troubles = troubles.filter { jobs.contains($0.key) }
        frameTroubles = frameTroubles.filter { jobs.contains($0.key) }
        for id in jobs where busy[id] == nil && (troubles[id].map { $0.until <= now } ?? true) {
            busy[id] = Task(priority: .utility) { await copy(id) }
        }
        var isMore = false
        for task in busy.values where await Self.value(of: task, within: .seconds(5)) == true {
            isMore = true
        }
        return isMore
    }

    /// `nil` if it takes longer. It goes on by itself.
    private static func value(of task: Task<Bool, Never>, within time: Duration) async -> Bool? {
        let (answers, answer) = AsyncStream<Bool?>.makeStream()
        Task { answer.yield(await task.value) }
        Task {
            try? await Task.sleep(for: time)
            answer.yield(nil)
        }
        return await answers.first { _ in true } ?? nil
    }

    private func copy(_ id: JobID) async -> Bool {
        defer { busy[id] = nil }
        let now = clock()
        let resting = (frameTroubles[id] ?? [:]).filter { $0.value.until > now }
        guard let job = try? store.job(id), let to = job.request.copyTo,
            let from = job.findings.folder ?? job.request.folder,
            let due = try? store.framesToCopy(of: id, except: Array(resting.keys), limit: Self.mostAtOnce)
        else { return false }
        let frames = FrameCopy(from: Self.folder(from), to: Self.folder(to))
        var drive = job.findings.copyDrive
        for (frame, earlier) in due {
            let known = drive
            let result = await work.run(in: Self.folder(to), patience: .seconds(600), wait: .init()) {
                // Without the drive, its folder would be made on this Mac's own disk.
                let drive = try Self.drive(of: to, known: known)
                return (try frames.copy(frame.files, digest: frame.digest, earlier: earlier), drive)
            }
            do {
                guard let (copied, found) = try result?.get() else {
                    throw FrameCopy.Problem.system("The drive with the folder for copies doesn't answer")
                }
                try store.record(copy: copied, of: frame.frame, job: id)
                if drive == nil, let found {
                    drive = found
                    try store.change(id) { $0.findings.copyDrive = found }
                }
                let wasStuck = troubles.removeValue(forKey: id) != nil
                if frameTroubles[id]?.removeValue(forKey: frame.frame) != nil || wasStuck {
                    store.note(.changed, "Frames are copied again", for: id, at: clock())
                }
            } catch {
                let problem = error as? FrameCopy.Problem
                let text = problem?.description ?? error.localizedDescription
                note("Frame \(frame.frame) isn't copied yet. \(text)", for: id)
                switch problem {
                // Only this frame. Looking at it again takes reading it, so not too often.
                case .inTheWay?, .changed?, .unreadable?, .damaged?:
                    frameTroubles[id, default: [:]][frame.frame] = Trouble(
                        text: text, until: clock().addingTimeInterval(300))
                default:
                    troubles[id] = Trouble(text: text, until: clock().addingTimeInterval(60))
                    return false
                }
            }
        }
        return due.count == Self.mostAtOnce
    }

    /// Says the same thing once, also across a restart.
    private func note(_ text: String, for id: JobID) {
        let same = text.drop { $0 != "." }
        let last = try? store.events(of: id).last { $0.text.contains("copied") }
        guard last?.text.hasSuffix(same) != true || last?.text.contains("isn't copied") != true else {
            return
        }
        store.note(.changed, text, for: id, at: clock())
    }

    private static func folder(_ path: String) -> URL { URL(filePath: path, directoryHint: .isDirectory) }

    /// Which drive the folder is on. It has to be there, and to be the same as before.
    private static func drive(of path: String, known: String?) throws -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Volumes" else { return nil }
        let drive = URL(filePath: "/Volumes/\(parts[1])")
        func values(_ url: URL) -> URLResourceValues? {
            try? url.resolvingSymlinksInPath().resourceValues(forKeys: [
                .volumeIdentifierKey, .volumeUUIDStringKey,
            ])
        }
        // A link to this Mac's own disk stands in `Volumes`, too.
        let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: drive.path)) != nil
        guard let there = values(drive),
            isLink || there.volumeIdentifier?.isEqual(values(URL(filePath: "/"))?.volumeIdentifier) == false
        else { throw FrameCopy.Problem.system("The drive \(parts[1]) isn't connected") }
        if let known, let found = there.volumeUUIDString, found != known {
            throw FrameCopy.Problem.system("Another drive named \(parts[1]) is connected")
        }
        return there.volumeUUIDString
    }
}
