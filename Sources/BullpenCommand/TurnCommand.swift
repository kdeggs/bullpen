import ArgumentParser
import BullpenCore
import BullpenMac
import BullpenProtocol
import BullpenSetup
import Darwin
import Foundation

struct TurnCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "turn", abstract: "Run your own script once the Mac has room.",
        discussion: """
            Your script runs right here, with its own input, output and environment, and this command returns its exit \
            code. If the job is cancelled before it starts, it returns 6. If something goes wrong in Bullpen itself, it \
            returns 125. In both cases your script doesn't run, and the message on standard error says why.

              bullpen turn -- ./render.sh

            If the script renders several frames, it can call bullpen checkpoint between them to let a quick job run.

            SIGTERM and SIGHUP are passed on to the script, and if programs it started are still running \
            \(Script.grace.components.seconds) seconds after it ends, they are stopped before this command returns.
            """)

    @Option(
        name: .long,
        help:
            "Name of the job. Defaults to the name of the script. Versions of one image with the same name can be compared in the app."
    )
    var name: String?
    @Option(name: .long, help: "A note on the job, such as what is different in this version.") var note:
        String?
    @Option(name: .long, help: "Estimated duration, such as 40s or 2h, if you know it.") var estimate: String?
    @Option(name: .long, help: "Memory the job needs, such as 18GB, if you know it.") var memory: String?
    @Option(name: .long, help: "Start only after this job has ended. Repeat for multiple jobs.") var after:
        [Int] = []
    @Option(name: .long, help: "first, next, background, after:<job>, hold or automatic.") var priority:
        String?
    @Flag(name: .long, help: "For scripts that mostly use the CPU, so they can run alongside a GPU job.")
    var cpu = false
    @Flag(
        name: .long,
        help: "For scripts that mostly use the GPU. This is the usual assumption, except for ffmpeg.")
    var gpu = false
    @Flag(name: .long, help: "Never pause this script, even if it calls bullpen checkpoint.") var noPauses =
        false
    @OptionGroup var inputs: InputOption
    @OptionGroup var who: AsOption
    @Argument(parsing: .postTerminator, help: "Your command, after --.") var command: [String] = []

    func run() async throws {
        guard !command.isEmpty else {
            throw ValidationError("Put your command after two dashes:  bullpen turn -- ./render.sh")
        }
        guard !(cpu && gpu) else { throw ValidationError("Choose either --cpu or --gpu") }
        let command = CommandLineText.found(command, path: ProcessInfo.processInfo.environment["PATH"] ?? "")
        var ask = TurnAsk(
            command: command, directory: FileManager.default.currentDirectoryPath, sender: who.sender)
        (ask.name, ask.note) = (name, note)
        ask.expectedSeconds = try estimate.map(seconds)
        ask.memoryBytes = try typed { try memory.map(JobOptions.memory) }
        ask.waitsFor = after.isEmpty ? nil : after.map { JobID($0) }
        ask.placement = try typed { try priority.map(JobOptions.placement) }
        ask.workload = cpu ? .cpu : gpu ? .gpu : nil
        ask.allowPauses = noPauses ? false : nil
        let style = Style.usual(for: STDERR_FILENO)
        do {
            let submitted = Date()
            ask.inputs = try await inputs.files(of: command, in: ask.directory)
            if let place = try await PlaceInside.enter(ask, style) {
                _ = await Self.filesChanged(ask.inputs, since: submitted, style)
                return try await Self.perform(command, inside: place, style)
            }
            let turn = try await Turn.wait(
                for: ask,
                new: (note == nil ? [] : ["--note"]) + (inputs.input.isEmpty ? [] : ["--input"]), style)
            let changed = await Self.filesChanged(ask.inputs, since: submitted, style)
            try await Self.perform(command, in: turn, filesChanged: changed, style)
        } catch let ended as Ended {
            throw ended
        } catch {
            // The script's own exit codes must not be mixed up with ours.
            _ = BullpenCommand.end(with: error, from: Self.self, style: style)
            throw Ended(.turnFailed)
        }
    }

    /// Looks at the files of the script again right before it starts, and says which ones aren't the same any more.
    private static func filesChanged(
        _ inputs: [InputFile]?, since submitted: Date, _ style: Style
    ) async -> [FileChange]? {
        guard let inputs else { return nil }
        let found = await Inputs.changes(since: inputs)
        for line in Reading.changes(found.changed, since: submitted, start: "The script runs with") {
            Out.aside(style.warn(line + "."))
        }
        if let unknown = Reading.unknown(found.unknown) { Out.aside(style.warn(unknown + ".")) }
        return found.changed.isEmpty ? nil : found.changed
    }

    /// Runs a step of another job. That one reports how it all ended.
    private static func perform(_ command: [String], inside place: PlaceInside, _ style: Style) async throws {
        do {
            let script = try Script(command, job: nil)
            var staying = Task { await place.stay(with: script.id) }
            defer { staying.cancel() }
            let ending = await script.end()
            if await script.hasToClearUp() {
                // The script is gone, so until the rest is too, this program stands for the step.
                staying.cancel()
                staying = Task { await place.stay(with: getpid()) }
                Self.explainClearingUp(style)
                await script.clearUp()
            }
            throw Ended(ending)
        } catch let failure as Script.Failure {
            Out.aside(failure.description)
            throw Ended(code: failure.exitCode)
        }
    }

    private static func explainClearingUp(_ style: Style) {
        Out.aside(
            style.warn(
                "Programs that the script started are still running. "
                    + "Bullpen stops them in \(Script.grace.components.seconds) s if they haven't ended by then."
            ))
    }

    private static func perform(
        _ command: [String], in turn: Turn, filesChanged: [FileChange]?, _ style: Style
    ) async throws {
        Out.aside("\(style.good("Starting job \(turn.job):")) \(style.dim(ShowCommand.quoted(command)))")
        let began = Date()
        let script: Script
        do { script = try Script(command, job: turn.job) } catch let failure as Script.Failure {
            Out.aside(failure.description)
            await turn.end(with: failure.exitCode, filesChanged: filesChanged)
            throw Ended(code: failure.exitCode)
        }
        let listening = Task {
            await turn.untilCancelled(script, filesChanged: filesChanged)
            guard !Task.isCancelled else { return }
            Out.aside(style.warn("Cancelled. Stopping the script."))
            await script.stop()
        }
        let ending = await script.end()
        if script.isStopping {
            // What it started may need a moment longer, and it still uses the Mac.
            await listening.value
        } else if await script.hasToClearUp() {
            await turn.standIn()
            Self.explainClearingUp(style)
            await script.clearUp()
        }
        listening.cancel()
        await turn.end(with: ending.code, filesChanged: filesChanged)
        let took = Words.length(Date().timeIntervalSince(began))
        Out.aside(
            ending.code == 0
                ? "\(style.good("Completed")) \(style.dim("in \(took)."))"
                : "\(style.bad("Ended with code \(ending.code)")) \(style.dim("after \(took)."))")
        throw Ended(ending)
    }
}

/// The script may return the same code, so the words tell the two apart.
private func cancelledBeforeStart(_ style: Style) -> Ended {
    Out.aside(style.warn("Cancelled before it started, so the script didn't run."))
    return Ended(.cancelled)
}

/// The place of the job this already runs in, shared with its other steps. The service decides whether there is one.
final class PlaceInside: Sendable {
    private let ask: TurnInsideAsk
    private let client: Locked<Client?>

    private init(_ ask: TurnInsideAsk, _ client: Client) {
        self.ask = ask
        self.client = Locked(client)
    }

    /// Returns once the step may run, or `nil` if it needs a turn of its own.
    static func enter(_ turn: TurnAsk, _ style: Style) async throws -> PlaceInside? {
        guard let number = ProcessInfo.processInfo.environment["BULLPEN_JOB"].flatMap({ Int($0) }) else {
            return nil
        }
        let ask = TurnInsideAsk(job: JobID(number), command: turn.command, workload: turn.workload)
        var patience = Patience(least: 10)
        while true {
            do {
                let client = try Service.connect()
                let telling = Task {
                    try await Task.sleep(for: .seconds(1))
                    Out.aside(style.warn("Part of job \(number). Waiting for the GPU."))
                }
                defer { telling.cancel() }
                let answer: TurnInsideAsk.Answer
                do { answer = try await client.ask(ask) } catch let problem as Problem
                    where problem.code == .unknownAsk
                {
                    return nil
                }
                if answer.needsTurn == true { return nil }
                guard answer.mayRun else {
                    throw cancelledBeforeStart(style)
                }
                guard turn.waitsFor == nil else {
                    throw Problem(
                        .notPossibleNow,
                        "This runs as part of job \(number), so it can't wait for another one. "
                            + "Use --after with job \(number) instead")
                }
                Out.aside(
                    style.dim("Part of job \(number), so it uses the place and the memory of that job."))
                if let words = Self.ignored(turn, in: number) { Out.aside(style.warn(words)) }
                return PlaceInside(ask, client)
            } catch let gone as Client.Unreachable {
                try await patience.wait(after: gone, style)
            }
        }
    }

    /// A step has no place, name or note of its own.
    static func ignored(_ turn: TurnAsk, in job: Int) -> String? {
        let options = [
            ("--name", turn.name != nil), ("--note", turn.note != nil), ("--memory", turn.memoryBytes != nil),
            ("--estimate", turn.expectedSeconds != nil), ("--priority", turn.placement != nil),
        ].filter(\.1).map(\.0)
        guard !options.isEmpty else { return nil }
        let names = options.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return options.count == 1
            ? "\(names) has no effect here. It belongs to job \(job)."
            : "\(names) have no effect here. They belong to job \(job)."
    }

    /// Tells which program the step is, and again after the service restarted. Its place is free once that is gone.
    func stay(with script: pid_t) async {
        var running = ask
        running.process = script
        var isKnown = false
        while !Task.isCancelled {
            var pause = Duration.seconds(2)
            do {
                let client = try client.withLock { $0 } ?? Service.connect()
                self.client.withLock { $0 = client }
                if isKnown {
                    _ = try await client.ask(AboutAsk())
                } else {
                    isKnown = try await client.ask(running).mayRun
                    // If the script of the whole job has just ended too, its `turn` is about to stand in for it.
                    if !isKnown, script == getpid() { pause = .milliseconds(200) }
                }
            } catch {
                client.withLock { $0 = nil }
                isKnown = false
            }
            try? await Task.sleep(for: pause)
        }
    }
}

/// A place on the Mac for a script, from asking for it to giving it back. It survives a restart of the service.
private final class Turn: Sendable {
    let job: JobID
    private let client: Locked<Client?>

    private init(_ job: JobID, _ client: Client) {
        self.job = job
        self.client = Locked(client)
    }

    /// Returns once the script may run. If the service restarts meanwhile, it asks again.
    /// - Parameter options: Those that an older service doesn't know.
    static func wait(for ask: TurnAsk, new options: [String], _ style: Style) async throws -> Turn {
        var patience = Patience()
        var said: String?
        while true {
            do {
                let client = try Service.connect()
                // Stopped with Ctrl-Z, it couldn't start anything, so it gives its place in line back meanwhile.
                let stopping = onStop { client.close() }
                defer { stopping.cancel() }
                let report = try await client.ask(ask)
                patience = Patience()
                if said == nil { Service.warn(client, about: options) }
                let telling = Task { [said] in
                    var said = said
                    while !Task.isCancelled {
                        let now = try await client.ask(ShowAsk(job: report.job))
                        // The amounts in it change all the time, and say nothing new.
                        if now.state != .rendering, let reason = now.reason {
                            let words = reason.replacing(/[\d.,]+/, with: "")
                            if words != said { Out.aside(style.warn(reason + ".")) }
                            said = words
                        }
                        try await Task.sleep(for: .seconds(3))
                    }
                }
                defer { telling.cancel() }
                guard try await client.ask(TurnWaitAsk(job: report.job)).mayRun else {
                    throw cancelledBeforeStart(style)
                }
                signal(SIGTSTP, Inherited.start.ignored.contains(SIGTSTP) ? SIG_IGN : SIG_DFL)
                return Turn(report.job, client)
            } catch let gone as Client.Unreachable {
                said = nil
                try await patience.wait(after: gone, style)
            }
        }
    }

    private static func onStop(_ work: @escaping @Sendable () -> Void) -> any DispatchSourceSignal {
        let source = DispatchSource.makeSignalSource(signal: SIGTSTP, queue: .global())
        guard !Inherited.start.ignored.contains(SIGTSTP) else {
            source.activate()
            return source
        }
        signal(SIGTSTP, SIG_IGN)
        source.setEventHandler {
            work()
            kill(getpid(), SIGSTOP)
        }
        source.activate()
        return source
    }

    /// Returns when somebody cancels the turn. While the service is gone nobody can, and the script goes on.
    func untilCancelled(_ script: Script, filesChanged: [FileChange]?) async {
        while !Task.isCancelled {
            do {
                let client = try reconnected()
                // From here on its place stays taken for as long as it runs, whatever happens to this program.
                _ = try await client.ask(
                    TurnStartedAsk(job: job, process: script.holder, filesChanged: filesChanged))
                if try await !client.ask(TurnCancelledAsk(job: job)).mayRun { return }
                return try await Task.sleep(for: .seconds(1_000_000))
            } catch is Client.Unreachable {
                client.withLock { $0 = nil }
            } catch is Problem {
                // An earlier service handed this turn out, and the one that runs now only watches it.
                if let report = try? await Service.ask(ShowAsk(job: job)), report.state == .cancelled {
                    return
                }
            } catch { return }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Names this program instead of a script that is over, so that steps inside the job can still tell that they are
    /// part of it. After a restart of the service, `untilCancelled` does the same.
    func standIn() async {
        _ = try? await client.withLock { $0 }?.ask(TurnStartedAsk(job: job, process: getpid()))
    }

    private func reconnected() throws -> Client {
        if let client = client.withLock({ $0 }) { return client }
        let new = try Service.connect()
        client.withLock { $0 = new }
        return new
    }

    /// Says how the script ended. The service may be restarting just now.
    func end(with code: Int32, filesChanged: [FileChange]?) async {
        for _ in 0..<(ServiceAgent(home: Service.home).isInstalled ? 60 : 20) {
            do {
                _ = try await reconnected().ask(
                    TurnEndAsk(job: job, exitCode: code, filesChanged: filesChanged))
                return
            } catch is Client.Unreachable {
                client.withLock { $0 = nil }
                try? await Task.sleep(for: .milliseconds(500))
            } catch { return }
        }
    }
}

/// The caller's own script, as if the shell had started it.
final class Script: Sendable {
    struct Failure: Error, CustomStringConvertible {
        var description: String
        var exitCode: Int32
    }
    struct Ending: Sendable {
        /// The one a shell shows, also for a script that a signal ended.
        var code: Int32
        var signal: Int32?
    }

    /// How long what a script leaves behind may take to end, once this program was told to end.
    static let grace: Duration = {
        #if DEBUG
            if let seconds = ProcessInfo.processInfo.environment["BULLPEN_TEST_GRACE"].flatMap({ Int($0) }) {
                return .seconds(seconds)
            }
        #endif
        return .seconds(10)
    }()

    let id: pid_t
    private let isOver: Locked<Bool>
    /// How often this program was told to end.
    private let timesTold = Locked(0)
    /// The script and everything it was seen to start. Only for when this program is told to end, because a script may
    /// leave something running on purpose.
    private let tree: Locked<ProcessTree?>
    private let stopping = Locked<Task<Void, Never>?>(nil)
    private let ending: Task<Ending, Never>

    /// - Parameter job: `nil` if it runs in a place that it has already.
    init(_ command: [String], job: JobID?) throws {
        let inherited = Inherited.start
        // Ctrl-C reaches the script from the terminal. This program stays to report how the script ends.
        for number in [SIGINT, SIGQUIT] { signal(number, SIG_IGN) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Everything the way the caller had it, and not the way this program needs it.
        var usual = sigset_t()
        sigemptyset(&usual)
        for number in Int32(1)..<32 where !inherited.ignored.contains(number) { sigaddset(&usual, number) }
        posix_spawnattr_setsigdefault(&attributes, &usual)
        var mask = inherited.mask
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        // Names and values as they are, because they don't have to be text.
        let raw = Inherited.rawCommand()
        let first = strdup(command[0])
        var arguments: [UnsafeMutablePointer<CChar>?] =
            raw.count == command.count
            ? [first] + raw.dropFirst().map { Optional($0) }
            : [first] + command.dropFirst().map { strdup($0) }
        arguments.append(nil)
        var variables: [UnsafeMutablePointer<CChar>?] = []
        var next = environ
        while let variable = next.pointee {
            if job == nil || strncmp(variable, "BULLPEN_JOB=", 12) != 0 { variables.append(variable) }
            next += 1
        }
        if let job { variables.append(strdup("BULLPEN_JOB=\(job)")) }
        variables.append(nil)

        var pid: pid_t = 0
        let result = posix_spawnp(&pid, command[0], nil, &attributes, &arguments, &variables)
        guard result == 0 else {
            // The codes a shell uses for the same thing.
            let isMissing = result == ENOENT
            throw Failure(
                description: isMissing
                    ? "\(command[0]) wasn't found"
                    : "\(command[0]) can't be run: \(String(cString: strerror(result)))",
                exitCode: isMissing ? 127 : 126)
        }
        let id = pid
        let isOver = Locked(false)
        self.id = id
        self.isOver = isOver
        tree = Locked(ProcessTable.identity(of: id).map { ProcessTree($0) })
        ending = Task.detached {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    // This only looks. The script keeps its number until it is collected, so no signal can reach
                    // another program that got the same one.
                    var info = siginfo_t()
                    while waitid(P_PID, id_t(id), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
                    var status: Int32 = 0
                    isOver.withLock { isOver in
                        while waitpid(id, &status, 0) == -1 && errno == EINTR {}
                        isOver = true
                    }
                    let signal = status & 0x7f
                    continuation.resume(
                        returning: signal == 0
                            ? Ending(code: (status >> 8) & 0xff) : Ending(code: 128 + signal, signal: signal))
                }
            }
        }
        // Whoever ends this program means the script. What the caller wanted ignored stays ignored.
        for number in [SIGTERM, SIGHUP] where !inherited.ignored.contains(number) {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { self.passOn(number) }
            source.activate()
            Self.sources.withLock { $0.append(source) }
        }
        // A signal to the whole process group can end the script before this program hears of it, and then nothing leads
        // to what it started any more.
        Task {
            while !isOver.withLock({ $0 }) {
                _ = left()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private static let sources = Locked<[any DispatchSourceSignal]>([])

    func end() async -> Ending { await ending.value }
    var isStopping: Bool { stopping.withLock { $0 != nil } }
    /// The program that shows whether the place is still in use. Once the script is over, that is this one.
    var holder: pid_t { isOver.withLock { $0 } ? getpid() : id }

    private func passOn(_ number: Int32) {
        isOver.withLock { isOver in
            timesTold.withLock { $0 += 1 }
            guard !isOver else { return }
            // Before the script can end.
            _ = left()
            kill(id, number)
        }
    }

    /// What still runs of the script and everything it started.
    private func left() -> [ProcessIdentity] { tree.withLock { Self.running(&$0) } }

    private static func running(_ tree: inout ProcessTree?) -> [ProcessIdentity] {
        // If macOS doesn't give the whole list, as in a sandbox, it may still tell about each of them.
        (tree?.alive() ?? []).filter { ProcessTable.identity(of: $0.pid) == $0 }
    }

    /// Whether this program was told to end, and the script has left something behind.
    func hasToClearUp() async -> Bool {
        guard !left().isEmpty else { return false }
        if timesTold.withLock({ $0 }) == 0, await end().code != 0 {
            // The same signal may have ended the script, and reach this program a moment later.
            try? await Task.sleep(for: .milliseconds(200))
        }
        return timesTold.withLock { $0 } > 0
    }

    /// Waits for what the script left behind, and then stops it. Being told to end once more, or a cancellation, cuts
    /// the wait short.
    func clearUp() async {
        let end = ContinuousClock.now + Self.grace
        // Signals that come together, such as SIGTERM and SIGHUP, count as one.
        try? await Task.sleep(for: .milliseconds(200))
        let times = timesTold.withLock { $0 }
        while ContinuousClock.now < end, !isStopping, timesTold.withLock({ $0 }) == times {
            if left().isEmpty { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        await stop()
    }

    /// Ends the script and everything it started, politely first and then less so. Returns when all of it is gone.
    func stop(patience: Duration = .seconds(10)) async {
        let work = isOver.withLock { isOver in
            stopping.withLock { stopping in
                if stopping == nil {
                    let wasTold = timesTold.withLock { $0 } > 0
                    let known =
                        (wasTold ? tree.withLock { $0 } : nil)
                        ?? (isOver ? nil : ProcessTable.identity(of: id).map { ProcessTree($0) })
                    stopping = known.map { known in Task { await Self.stop(known, patience) } }
                }
                return stopping
            }
        }
        await work?.value
    }

    private static func stop(_ known: ProcessTree, _ patience: Duration) async {
        var tree: ProcessTree? = known
        for number in [SIGINT, SIGTERM, SIGKILL] {
            for one in running(&tree) { kill(one.pid, number) }
            let end = ContinuousClock.now + patience
            while ContinuousClock.now < end {
                if running(&tree).isEmpty { return }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ work: (inout Value) -> Result) -> Result { lock.withLock { work(&value) } }
}

struct CheckpointCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "checkpoint",
        abstract: "Call between frames to let a quick job run.",
        discussion: """
            Returns when the script can continue, which is right away unless a quick job runs first. If the job was \
            cancelled, it returns 6 and the script should stop.

            This only does something in a script that runs with bullpen turn.
            """)

    @Option(name: .long, help: "The job, if it's not the one this script belongs to.") var job: Int?

    func run() async throws {
        let name = ProcessInfo.processInfo.environment["BULLPEN_JOB"]
        guard let number = job ?? name.flatMap({ Int($0) }) else { return }
        var patience = Patience(isEndless: true)
        var mayStandStill = false
        while true {
            do {
                let client = try Service.connect()
                mayStandStill = true
                patience = Patience(isEndless: true)
                if try await !client.ask(TurnCheckpointAsk(job: JobID(number))).mayRun {
                    throw Ended(.cancelled)
                }
                return
            } catch let gone as Client.Unreachable {
                // A script must not stop because Bullpen isn't there, and it has its place on record. If it has asked
                // already, another job may have that place now. So it asks again, for as long as Bullpen is installed.
                guard mayStandStill else { return }
                do {
                    try await patience.wait(after: gone, .usual(for: STDERR_FILENO))
                } catch is Client.Unreachable {
                    return Out.aside(
                        "The Bullpen service didn't come back, so this script continues without it.")
                }
            } catch let problem as Problem where [.notPossibleNow, .noSuchJob].contains(problem.code) {
                // The same script also runs without a turn.
                return
            }
        }
    }
}
