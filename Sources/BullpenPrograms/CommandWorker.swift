import BullpenCore
import Foundation

/// Renders frames with a command that starts anew for each one, such as `./render.sh --frame {frame}`.
///
/// `{frame}` becomes the frame number, `{frame:4}` the same with leading zeros, and `{into}` the folder the command
/// has to save in.
public actor CommandWorker: FrameWorker {
    private let queue = DispatchSerialQueue(label: "Command")
    /// Starting a program can wait for a drive, so it happens away from everything else.
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let command: [String]
    private let setup: ChildProcess.Setup
    private let frames: FrameSet?
    private var willRun: ChildProcess.WillRun = { _ in }
    private var isInterrupted = false
    public private(set) var program: ChildProcess?

    public init(_ command: [String], frames: FrameSet?, setup: ChildProcess.Setup) {
        self.command = command
        self.frames = frames
        self.setup = setup
    }

    /// What is missing in a command like this, as a sentence, or `nil` if it is complete.
    public static func problem(with command: [String]) -> String? {
        if !command.contains(where: { $0.contains("{frame") }) {
            return "The command for one frame needs {frame} where the frame number goes"
        }
        if !command.contains(where: { $0.contains("{into}") }) {
            return "The command for one frame needs {into} where the output folder goes"
        }
        return nil
    }

    static func fill(_ command: [String], frame: Int, into folder: String) -> [String] {
        command.map { word in
            word.replacing(/\{frame(?::(\d))?\}/) { match in
                let digits = match.1.flatMap { Int($0) } ?? 1
                let number = String(abs(frame))
                let zeros = String(repeating: "0", count: max(0, digits - number.count))
                return (frame < 0 ? "-" : "") + zeros + number
            }.replacing("{into}", with: folder)
        }
    }

    public func open(willRun: @escaping ChildProcess.WillRun) async throws -> SceneFacts {
        self.willRun = willRun
        if let problem = Self.problem(with: command) { throw FrameFailure.impossible(problem) }
        var facts = SceneFacts()
        facts.frames = frames
        return facts
    }

    public func render(
        _ frame: Int, into folder: String, progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws {
        guard !isInterrupted else { throw FrameFailure.interrupted }
        var setup = setup
        setup.command = Self.fill(
            command, frame: frame, into: folder.hasSuffix("/") ? String(folder.dropLast()) : folder)
        let started = try ChildProcess(setup, willRun: willRun)
        program = started
        defer { program = nil }
        let ending = await started.end()
        // Nothing stays open between frames, so a failure never means starting something again first.
        if isInterrupted { throw FrameFailure.interrupted }
        guard ending.isSuccess else { throw FrameFailure.failed(FrameFailure.ended(ending).sentence) }
    }

    public func close() async {}
    public func interrupt() async {
        isInterrupted = true
        await program?.stop()
    }
}
