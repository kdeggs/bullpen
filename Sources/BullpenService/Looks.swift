import BullpenCore
import BullpenFrames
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

    public init(store: Store, clock: @escaping @Sendable () -> Date = { Date() }) {
        (self.store, self.clock) = (store, clock)
    }

    public func want(_ job: JobID) { wanted.insert(job) }

    /// Returns whether there may be more right away.
    @discardableResult
    public func lookAtDue() async -> Bool {
        let now = clock()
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
