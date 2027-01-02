import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation

/// Runs the command that a job names for its end.
///
/// It is on record that one is due, and that is taken away right before it runs. So a restart in between never runs one
/// twice.
public actor Afterwards {
    /// How long after the end of its job a command waits for copies, such as on a drive that is away. Then it doesn't run
    /// at all, because it may delete frames that have no copy.
    static let patience: TimeInterval = 7 * 86400
    /// How many looks in a row without a new copy it takes to give up once that time is over, about an hour. The Mac may
    /// have been off or asleep until then, with the drive connected, and time that it sleeps doesn't count.
    static let lastLooks = 1800

    private let store: Store
    private let workshop: Workshop
    private let clock: @Sendable () -> Date
    private let isOver: @Sendable (JobRecord) async -> Bool
    /// Each on its own, because one can take as long as it likes.
    private var running: [JobID: Task<Void, Never>] = [:]
    private let awake = KeepAwake()
    /// Jobs whose command has to wait and whose log says why already, with the time each of them ended.
    private var explained: [JobID: Date] = [:]
    /// Jobs whose command has waited long enough, and the looks since the last copy was made.
    private var overdue: [JobID: (endedAt: Date, left: Int, looks: Int)] = [:]
    /// Commands that the Mac stays awake for. One that never ends doesn't count for longer than an hour.
    private var working: Set<JobID> = []

    public init(store: Store, workshop: Workshop, engine: Engine) {
        self.init(store: store, workshop: workshop) { await engine.isOver($0) }
    }
    /// - Parameter isOver: Whether nothing more happens to a job that has ended.
    init(
        store: Store, workshop: Workshop, clock: @escaping @Sendable () -> Date = { Date() },
        isOver: @escaping @Sendable (JobRecord) async -> Bool
    ) {
        (self.store, self.workshop, self.clock, self.isOver) = (store, workshop, clock, isOver)
    }

    public func runDue() async {
        for job in (try? store.jobsWithCommandDue()) ?? [] {
            guard await isOver(job) else {
                if let left = try? store.copiesLeft(of: job.id), left > 0, let endedAt = job.endedAt {
                    waitForCopies(job.id, endedAt: endedAt, left: left)
                }
                continue
            }
            guard running[job.id] == nil else { continue }
            running[job.id] = Task(priority: .utility) {
                stayAwake(for: job.id, true)
                let nap = Task {
                    try await Task.sleep(for: .seconds(3600))
                    stayAwake(for: job.id, false)
                }
                await run(job)
                nap.cancel()
                stayAwake(for: job.id, false)
                running[job.id] = nil
            }
        }
    }
    /// Says once what the command waits for, and gives up when that takes too long.
    private func waitForCopies(_ job: JobID, endedAt: Date, left: Int) {
        let now = clock()
        let waited = now.timeIntervalSince(endedAt)
        if waited >= Self.patience {
            guard let seen = overdue[job], seen.endedAt == endedAt, seen.left == left else {
                overdue[job] = (endedAt, left, 0)
                return
            }
            overdue[job]!.looks += 1
            guard seen.looks + 1 >= Self.lastLooks else { return }
            overdue[job] = nil
            var isGivenUp = false
            _ = try? store.change(job) {
                // Somebody may have resumed it just now.
                guard $0.state.hasEnded, $0.endedAt == endedAt, $0.findings.isCommandDue == true else {
                    return
                }
                $0.findings.isCommandDue = nil
                isGivenUp = true
            }
            guard isGivenUp else { return }
            store.note(
                .changed,
                "The command for the end of the job didn't run, because \(Words.count(left, "frame")) still \(left == 1 ? "has" : "have") no copy after \(Words.length(waited))",
                for: job, at: now)
        } else if waited > 60, explained[job] != endedAt {
            explained[job] = endedAt
            // Seen from the end of the job, so that it is a date. "Tomorrow" would be wrong a day later.
            let limit = Reading.day(endedAt.addingTimeInterval(Self.patience), now: endedAt)
            store.note(
                .changed,
                "The command for the end of the job waits for the copies of \(Words.count(left, "frame")), at least until \(limit). If any are still missing after that, it doesn't run",
                for: job, at: now)
        }
    }
    private func stayAwake(for job: JobID, _ isWorking: Bool) {
        if isWorking { working.insert(job) } else { working.remove(job) }
        awake.set(!working.isEmpty)
    }

    /// For tests.
    func wait() async { for task in running.values { await task.value } }

    private func run(_ job: JobRecord) async {
        var isDue = false
        _ = try? store.change(job.id) {
            // Somebody may have resumed it just now.
            guard $0.state.hasEnded, $0.findings.isCommandDue == true else { return }
            // From here on, the command has the frames, so the checks leave them alone.
            ($0.findings.isCommandDue, $0.findings.sendsBack) = (nil, nil)
            isDue = true
        }
        guard isDue, let setup = workshop.afterwards(job) else { return }
        let name = setup.command.first?.split(separator: "/").last.map(String.init) ?? "The command"
        func note(_ text: String) { store.note(.changed, text, for: job.id, at: clock()) }
        do {
            let program = try await ChildProcess.launch(setup, wait: .init()) { _ in }
            note("Runs \(name), because the job has ended")
            switch await program.end() {
            case .exited(0): note("\(name) is done")
            case .exited(let code): note("\(name) ended with code \(code). The log of the job may say why")
            case .signaled(let signal): note("\(name) was ended by signal \(signal)")
            }
        } catch {
            let why = (error as? ChildProcess.LaunchFailure)?.sentence ?? error.localizedDescription
            note("The command for the end of the job didn't run. \(why)")
        }
    }
}

extension Workshop {
    /// Words that are only known once the job has ended.
    private static var blanks: Regex<(Substring, Substring)> { /\{(job|name|state|folder|reason)\}/ }

    /// Why the command for the end of a job couldn't run if the job ended now. The render may still make its program, so
    /// this is only a warning. `nil` if the drive takes its time, because nobody should wait for this.
    func problemAfterwards(_ request: JobRecord.Request) async -> String? {
        guard let program = request.afterwards?.first, !program.contains(Self.blanks) else { return nil }
        let (path, directory) = (environment(of: request)["PATH"], request.directory)
        let found = await DriveWork.shared.run(
            in: "Look for \(program) from \(directory)", patience: .seconds(1), wait: .init()
        ) { _ in ChildProcess.obstacle(to: program, in: path, from: directory) }
        guard let obstacle = (try? found?.get()).flatMap(\.self) else { return nil }
        let what =
            switch obstacle {
            case .missing(let file): "\(file), which doesn't exist"
            case .notFound(let path):
                "\(program), which is neither in the working folder \(directory) nor in PATH (\(path))"
            case .folder(let file): "\(file), which is a folder"
            case .notExecutable(let file): "\(file), which isn't executable"
            case .closed(let file, let code):
                "\(file), which can't be opened: \(String(cString: strerror(code)))"
            }
        return
            "The command for the end of the job needs \(what). It won't run unless that changes before the job ends"
    }

    /// The command, with what became of the job in its words and in its environment.
    func afterwards(_ job: JobRecord) -> ChildProcess.Setup? {
        guard let command = job.request.afterwards, !command.isEmpty else { return nil }
        let facts = [
            "job": "\(job.id)", "name": job.request.name, "state": job.state.rawValue,
            "folder": job.findings.folder ?? job.request.folder ?? "", "reason": job.reason ?? "",
        ]
        var environment = environment(of: job)
        for (name, value) in facts { environment["BULLPEN_\(name.uppercased())"] = value }
        return ChildProcess.Setup(
            command: command.map { word in
                // At once, so that a name with braces in it stays as it is.
                word.replacing(Self.blanks) { facts[String($0.1)] ?? "" }
            }, directory: job.request.directory, environment: environment, log: log(of: job))
    }
}
