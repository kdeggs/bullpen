import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import Foundation

/// Looks at every finished frame once, beside the render, so that the checks can compare it with its neighbors.
public actor Looks {
    private let store: Store
    private let clock: @Sendable () -> Date
    /// A folder that can't be read right now, and when to try again.
    private var rests: [JobID: Date] = [:]
    /// The frame that the drive gave no answer about.
    private var silent: [JobID: Int] = [:]
    /// Older jobs that somebody asked about.
    private var wanted: Set<JobID> = []
    private static let mostAtOnce = 10
    /// The history can be long, so without being asked it looks only at what is new.
    private static let isNew: Double = 7 * 86400
    /// How long it remembers them after a job has ended. Longer than they count as new, or it would look again right away.
    static let isOld: Double = 14 * 86400
    /// When somebody asked about each job last.
    private var askedAt: [JobID: Date] = [:]
    /// When it forgets old ones again. Not right after a start, because what was due when the service ended comes first.
    private var tidiesAt: Date?

    public init(store: Store, clock: @escaping @Sendable () -> Date = { Date() }) {
        (self.store, self.clock) = (store, clock)
    }

    public func want(_ job: JobID) {
        wanted.insert(job)
        askedAt[job] = clock()
    }

    /// Once a day. What somebody has looked at lately stays for another day.
    private func forgetOld(_ now: Date) {
        let due = tidiesAt ?? now.addingTimeInterval(3600)
        // A clock that was wrong doesn't put it off for long.
        tidiesAt = min(due, now.addingTimeInterval(86400))
        guard due <= now else { return }
        askedAt = askedAt.filter { now.timeIntervalSince($0.value) < 86400 }
        try? store.forgetLooks(endedBefore: now.addingTimeInterval(-Self.isOld), except: Set(askedAt.keys))
        tidiesAt = now.addingTimeInterval(86400)
    }

    /// Returns whether there may be more right away.
    @discardableResult
    public func lookAtDue() async -> Bool {
        let now = clock()
        forgetOld(now)
        let due = try? store.framesToSee(
            since: now.addingTimeInterval(-Self.isNew), or: wanted, limit: Self.mostAtOnce,
            except: Set(rests.filter { $0.value > now }.keys))
        guard let due, !due.isEmpty else {
            wanted = []
            return false
        }
        for frame in due where rests[frame.job].map({ $0 <= clock() }) ?? true {
            guard let job = try? store.job(frame.job), let folder = job.findings.folder ?? job.request.folder,
                let file = Engine.main(frame.files)
            else {
                try? store.record(look: nil, of: frame)
                continue
            }
            let place = URL(filePath: folder, directoryHint: .isDirectory)
            let result = await DriveWork.shared.run(in: place, patience: .seconds(60), wait: .init()) {
                func isThere(_ url: URL) -> Bool {
                    FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
                }
                // A drive that is away says nothing about the frame.
                guard isThere(place) else { throw FrameProblem(file: file, kind: .missing) }
                let url = place.appending(path: file)
                // Somebody may have moved one frame away. The others are still there to be looked at.
                return isThere(url) ? FrameLook.read(url) : nil
            }
            if case .success(let look)? = result {
                (rests[frame.job], silent[frame.job]) = (nil, nil)
                try? store.record(look: look, of: frame)
            } else {
                if result == nil {
                    // Twice the same one: something is wrong with it, and it must not hold up the others.
                    if silent.updateValue(frame.frame, forKey: frame.job) == frame.frame {
                        try? store.record(look: nil, of: frame)
                    }
                }
                rests[frame.job] = clock().addingTimeInterval(300)
            }
        }
        return true
    }
}
