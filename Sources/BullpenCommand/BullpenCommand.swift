import ArgumentParser
import BullpenCore
import BullpenProtocol
import BullpenSetup
import Darwin
import Foundation

/// The `bullpen` command.
public struct BullpenCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "bullpen", abstract: "A render queue for this Mac.",
        version: "bullpen \(Bullpen.version)",
        subcommands: [
            AddCommand.self, AgainCommand.self, RunCommand.self, TurnCommand.self, WatchCommand.self,
            StatusCommand.self,
            ShowCommand.self, LogCommand.self, WaitCommand.self, PriorityCommand.self, NoteCommand.self,
            PauseCommand.self, ResumeCommand.self, StopCommand.self, CancelCommand.self, ApproveCommand.self,
            RequestsCommand.self, PresetsCommand.self, PluginsCommand.self,
            CheckpointCommand.self, ImageCommand.self, MacCommand.self, SettingsCommand.self,
            FindCommand.self,
            HistoryCommand.self,
            CheckCommand.self, RerenderCommand.self, MarkCommand.self, SpaceCommand.self, TrashCommand.self,
            ExportCommand.self,
            GuideCommand.self,
            AgentsCommand.self,
            FeedbackCommand.self, UpdateCommand.self, ServiceCommand.self, UninstallCommand.self,
        ])

    public init() {}
    public func run() async throws { try await StartScreen.show() }

    /// Call this first, on the main thread. The threads that asynchronous code runs on block most signals, and a
    /// script that inherited that couldn't be stopped.
    public static func rememberStart() {
        precondition(pthread_main_np() == 1)
        _ = Inherited.start
    }

    /// Runs the command and ends with one of the documented exit codes.
    public static func start() async -> Never {
        // Writing to a program that has left is handled where it is written.
        signal(SIGPIPE, SIG_IGN)
        var kind: any ParsableCommand.Type = Self.self
        do {
            var command = try parseAsRoot()
            kind = type(of: command)
            if var command = command as? any AsyncParsableCommand {
                try await command.run()
            } else {
                try command.run()
            }
            Darwin.exit(ExitCode.done.rawValue)
        } catch {
            if let number = (error as? Ended)?.signal, [SIGINT, SIGTERM, SIGHUP].contains(number) {
                // Ended the same way as the script, so that Ctrl-C also stops the loop around it.
                signal(number, SIG_DFL)
                kill(getpid(), number)
                sleep(1)
            }
            Darwin.exit(end(with: error, from: kind))
        }
    }

    /// Says what went wrong, and returns the exit code for it.
    static func end(
        with error: any Error, from kind: any ParsableCommand.Type = Self.self,
        style: Style = .usual(for: STDERR_FILENO)
    ) -> Int32 {
        switch error {
        case let ended as Ended: return ended.code
        case let problem as Problem:
            let isRefused = problem.code == .needsApproval
            let isWrong = problem.code == .badRequest || problem.code == .noSuchJob
            Out.aside(isRefused ? "\(style.warn("Not allowed.")) \(problem.message)" : problem.message)
            return (isRefused ? ExitCode.needsApproval : isWrong ? .usage : .failed).rawValue
        case let unreachable as Client.Unreachable:
            Out.aside(Service.explain(unreachable))
            return ExitCode.serviceUnreachable.rawValue
        case let failure as ServiceAgent.Failure:
            Out.aside(failure.description)
            return ExitCode.serviceUnreachable.rawValue
        case is ValidationError, is CleanExit: return usage(error, kind)
        case _ where String(reflecting: type(of: error)).hasPrefix("ArgumentParser."):
            return usage(error, kind)
        default:
            Out.aside("Something unexpected happened: \(error)")
            return ExitCode.failed.rawValue
        }
    }

    private static func usage(_ error: any Error, _ kind: any ParsableCommand.Type) -> Int32 {
        // Help and version are errors to the parser, and fine for everybody else.
        let isFine = kind.exitCode(for: error).isSuccess
        if isFine || kind == Self.self {
            let message = kind.fullMessage(for: error)
            if !message.isEmpty { isFine ? Out.line(message) : Out.aside(message) }
        } else {
            // The parser only knows the last word of the command, and `add --help` alone doesn't work.
            let name = kind.configuration.commandName ?? ""
            Out.aside("\(kind.message(for: error))\nTo see how it works:  bullpen \(name) --help")
        }
        return isFine ? ExitCode.done.rawValue : ExitCode.usage.rawValue
    }
}

typealias ExitCode = BullpenProtocol.ExitCode

/// Ends the command with a code. Everything has been said already.
struct Ended: Error {
    var code: Int32
    /// The signal that ended the script, if one did.
    var signal: Int32?
    init(_ code: ExitCode) { self.code = code.rawValue }
    init(code: Int32) { self.code = code }
    init(_ ending: Script.Ending) {
        code = ending.code
        signal = ending.signal
    }
}

/// Options that many commands share.
struct Common: ParsableArguments {
    @Flag(name: .long, help: "Print JSON for a script to read.") var json = false
}

struct AsOption: ParsableArguments {
    @Option(name: .customLong("as"), help: "Your name, if you are an agent that Bullpen doesn't recognize.")
    var name: String?
    var sender: Sender { Caller.sender(as: name) }
}

/// How long to wait for a service that doesn't answer, because it may be restarting.
struct Patience {
    private var tries = 0
    /// For something that a service started, so there was one a while ago.
    private let least: Int
    /// Whether it waits for as long as the service is installed. macOS starts that one again.
    private let isEndless: Bool
    /// The most tries, whatever there was.
    private let limit: Int

    init(least: Int = 0, isEndless: Bool = false, limit: Int = .max) {
        self.least = least
        self.limit = limit
        self.isEndless = isEndless
    }

    /// How often to try, at one try a second.
    func most(isInstalled: Bool, wasThere: Bool) -> Int {
        min(limit, isEndless && isInstalled ? .max : isInstalled || wasThere ? 60 : least)
    }

    mutating func wait(after error: Client.Unreachable, _ style: Style) async throws {
        let most = most(
            isInstalled: ServiceAgent(home: Service.home).isInstalled,
            wasThere: Service.wasThere.withLock { $0 })
        guard error == .notRunning, tries < most else { throw error }
        tries += 1
        if tries == 3 {
            Out.aside(
                style.warn(
                    "The Bullpen service isn't answering. It may be restarting, so this will try again."))
        }
        try await Task.sleep(for: .seconds(1))
    }
}

/// The way to the service.
enum Service {
    static var home: BullpenHome { BullpenHome() }

    /// Whether it answered this command before. Then it is probably only restarting.
    fileprivate static let wasThere = Locked(false)

    static func connect() throws -> Client {
        let client = try Client(path: home.socket)
        wasThere.withLock { $0 = true }
        return client
    }

    static func ask<A: Ask>(_ ask: A) async throws -> A.Answer { try await connect().ask(ask) }

    /// A service from before these options came takes the job and says nothing about them.
    static func warn(_ client: Client, about options: [String]) {
        guard let words = ignored(options, by: client.serviceVersion) else { return }
        Out.aside(Style.usual(for: STDERR_FILENO).warn(words))
    }
    static func ignored(_ options: [String], by service: ProtocolVersion?) -> String? {
        guard !options.isEmpty, service?.includes(ProtocolVersion(major: 1, minor: 2)) == false else {
            return nil
        }
        return
            "The running Bullpen service is older than this command and ignores \(options.joined(separator: " and ")). To update it:  bullpen service install"
    }

    /// Asks again while the service restarts. For questions that change nothing, or nothing more the second time.
    ///
    /// - Parameter tries: The most times to ask again, at one a second.
    static func askPatiently<A: Ask>(_ ask: A, tries: Int = .max) async throws -> A.Answer {
        var patience = Patience(limit: tries)
        while true {
            do { return try await self.ask(ask) } catch let gone as Client.Unreachable {
                try await patience.wait(after: gone, .usual(for: STDERR_FILENO))
            }
        }
    }

    /// The job that this command runs in, if there is one. The variable alone doesn't say, because it can end up anywhere.
    static func jobAround() async -> JobID? {
        guard let number = ProcessInfo.processInfo.environment["BULLPEN_JOB"].flatMap({ Int($0) }) else {
            return nil
        }
        // Processor work inside a job may always run, so this changes nothing.
        let ask = TurnInsideAsk(job: JobID(number), command: [], workload: .cpu)
        return (try? await self.ask(ask))?.mayRun == true ? JobID(number) : nil
    }

    static func explain(
        _ why: Client.Unreachable, home: BullpenHome = home,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        switch why {
        case .notRunning:
            return ServiceAgent(home: home).isInstalled
                ? "The Bullpen service isn't running. To start it:  bullpen service restart"
                : "The Bullpen service isn't installed. To install it:  bullpen service install"
        case .notAllowed:
            let start =
                "This program isn't allowed to reach the Bullpen service, because it runs in a sandbox."
            switch Caller.agent(in: environment)?.name {
            case "Claude Code":
                return start
                    + "\nTo allow it, add this path to sandbox.network.allowUnixSockets in the settings of "
                    + "Claude Code:\n  \(home.socket.tilde)"
            case "Codex":
                return start
                    + "\nRun the command outside the sandbox, or allow this socket:\n  \(home.socket.tilde)"
            default: return start + " It has to allow this socket:\n  \(home.socket.tilde)"
            }
        case .other(let reason): return "The Bullpen service can't be reached: \(reason)"
        }
    }
}

/// JSON the way it reads best. The words are the ones on the wire.
func printJSON(_ value: some Encodable) throws {
    let data = try Wire.encode(Versioned(value: value), isReadable: true)
    Out.line(String(decoding: data, as: UTF8.self))
}

/// An answer with the version of its format, the same one as on the socket.
private struct Versioned<Value: Encodable>: Encodable {
    let value: Value
    private enum Key: String, CodingKey { case version = "v" }

    func encode(to encoder: any Encoder) throws {
        try value.encode(to: encoder)
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(ProtocolVersion.current, forKey: .version)
    }
}

/// `12`, or `job 12` for people who type it out.
struct JobArgument: ParsableArguments {
    @Argument(help: "The number of the job.") var job: Int
    var id: JobID { JobID(job) }
}

/// Reads something that was typed. What is wrong with it is said along with the way to the help.
func typed<Value>(_ work: () throws -> Value) throws -> Value {
    do { return try work() } catch let problem as Problem { throw ValidationError(problem.message) }
}

func seconds(_ text: String) throws -> Double {
    guard let seconds = TypedAmount.seconds(text), seconds > 0 else {
        throw ValidationError("\"\(text)\" isn't a time. Use something like 40s, 9m or 1h30m")
    }
    return seconds
}
