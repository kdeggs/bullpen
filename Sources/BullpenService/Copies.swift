import BullpenCore
import BullpenFrames
import BullpenMac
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
    private let patience: Duration
    private let work = DriveWork.shared
    /// What stops all copies of a job, such as a drive that is away.
    private var troubles: [JobID: Trouble] = [:]
    /// Frames that can't be copied while the others can.
    private var frameTroubles: [JobID: [Int: Trouble]] = [:]
    /// Whether the last word in the log is that something can't be copied.
    private var said: [JobID: Bool] = [:]
    /// Each job on its own, so that a drive that hangs holds up nobody else.
    private var busy: [JobID: Task<Bool, Never>] = [:]
    private static let mostAtOnce = 20

    /// - Parameter patience: How long `copyDue` waits before it lets the copies go on by themselves.
    public init(
        store: Store, patience: Duration = .seconds(5), clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        (self.store, self.patience, self.clock) = (store, patience, clock)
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
        // Copies that take longer than this waits go on in the background.
        let (answers, answer) = AsyncStream<Bool?>.makeStream()
        let tasks = Array(busy.values)
        for task in tasks { Task { answer.yield(await task.value) } }
        let limit = Task { [patience] in
            try? await Task.sleep(for: patience)
            answer.yield(nil)
        }
        defer { limit.cancel() }
        var (left, isMore) = (tasks.count, false)
        guard left > 0 else { return false }
        for await one in answers {
            guard let one else { break }
            isMore = isMore || one
            left -= 1
            if left == 0 { break }
        }
        return isMore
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
                troubles[id] = nil
                frameTroubles[id]?[frame.frame] = nil
                if frameTroubles[id]?.isEmpty ?? true, isSaid(id), (try? store.copiesLeft(of: id)) == 0 {
                    said[id] = false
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

    /// Says once that something is wrong, until everything is copied again. The job itself says what is wrong now.
    private func note(_ text: String, for id: JobID) {
        guard !isSaid(id) else { return }
        said[id] = true
        store.note(.changed, text, for: id, at: clock())
    }

    /// The service before may have said it.
    private func isSaid(_ id: JobID) -> Bool {
        if let known = said[id] { return known }
        let last = try? store.events(of: id).last { $0.text.contains("copied") }
        let isSaid = last?.text.contains("isn't copied yet") == true
        said[id] = isSaid
        return isSaid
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
