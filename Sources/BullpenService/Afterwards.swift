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
    private let store: Store
    private let workshop: Workshop
    private let clock: @Sendable () -> Date
    private let isOver: @Sendable (JobRecord) async -> Bool
    /// Each on its own, because one can take as long as it likes.
    private var running: [JobID: Task<Void, Never>] = [:]
    private let awake = KeepAwake()
    /// Ends of jobs whose command had to wait, and whose log says why.
    private var explained: [JobID: Date] = [:]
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
                if let left = try? store.copiesLeft(of: job.id), left > 0, let endedAt = job.endedAt,
                    clock().timeIntervalSince(endedAt) > 60, explained[job.id] != endedAt
                {
                    explained[job.id] = endedAt
                    store.note(
                        .changed,
                        "The command for its end waits for the copies of \(Words.count(left, "frame"))",
                        for: job.id, at: clock())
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
                word.replacing(/\{(job|name|state|folder|reason)\}/) { facts[String($0.1)] ?? "" }
            }, directory: job.request.directory, environment: environment, log: log(of: job))
    }
}
