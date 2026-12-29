import BullpenCore
import Foundation

/// Keeps one Blender open and asks it for frames, through the driver in `Programs/blender/driver.py`.
public actor BlenderWorker: FrameWorker {
    private struct Event: Decodable {
        var event: String
        var frame: Int?
        var sample: Int?
        var samples: Int?
        var files: [String]?
        var message: String?
        var blender: String?
        var engine: String?
        var first: Int?
        var last: Int?
        var step: Int?
        var width: Int?
        var height: Int?
        var format: String?
        var fps: Double?
        var folder: String?
        var sizeOfEveryFile: Bool?
        var bitDepth: Int?
        var device: String?
        var noiseThreshold: Double?
        var denoiser: String?
        var shutter: Double?
        var color: String?
        var look: String?
        var lookName: String?
    }
    private struct Request: Encodable {
        var `do`: String
        var frame: Int?
        var into: String?
    }

    /// A file the driver leaves next to the frame when all of it is saved. If the service is gone by then, the next one
    /// knows that it can use the frame.
    public static let finishedMark = ".finished"

    private let setup: ChildProcess.Setup
    private let asked: FrameSet?
    private let patience: Duration
    private var isInterrupted = false
    private let wait = DriveWork.Wait()
    private var events: AsyncStream<Event>.Iterator?
    public private(set) var program: ChildProcess?

    /// - Parameters:
    ///   - driver: The path of the driver script.
    ///   - patience: How long Blender may take to quit after its last frame.
    public init(
        _ command: BlenderCommand, driver: String, directory: String, environment: [String: String],
        log: String, patience: Duration = .seconds(20)
    ) {
        self.patience = patience
        setup = ChildProcess.Setup(
            command: command.driven(by: driver), directory: directory, environment: environment, log: log,
            hasChannel: true)
        asked = command.frames
    }

    public func open(willRun: @escaping ChildProcess.WillRun) async throws -> SceneFacts {
        guard !isInterrupted else { throw FrameFailure.interrupted }
        let program: ChildProcess
        do {
            program = try await ChildProcess.launch(setup, wait: wait, willRun: willRun)
        } catch {
            throw isInterrupted ? FrameFailure.interrupted : error
        }
        self.program = program
        guard !isInterrupted else {
            await program.stop(patience: .seconds(3))
            throw await gone()
        }
        events = Self.events(from: program).makeAsyncIterator()
        while let event = await next() {
            switch event.event {
            case "ready": return facts(event)
            case "failed": throw FrameFailure.impossible(event.message ?? "Blender can't render this scene")
            default: continue
            }
        }
        throw await gone()
    }

    public func render(
        _ frame: Int, into folder: String, progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws {
        guard !isInterrupted, program != nil else { throw await gone() }
        do {
            try ask(Request(do: "render", frame: frame, into: folder))
        } catch {
            throw await gone()
        }
        while let event = await next() {
            guard event.frame == frame else { continue }
            switch event.event {
            case "progress":
                if let done = event.sample, let total = event.samples { progress(done, total) }
            case "wrote": return
            case "failed": throw FrameFailure.failed(event.message ?? "Blender didn't say why")
            default: continue
            }
        }
        throw await gone()
    }

    public func close() async {
        guard let program else { return }
        try? ask(Request(do: "quit"))
        try? program.channel?.write.close()
        if await program.end(within: patience) == nil { await program.stop() }
        self.program = nil
        events = nil
    }

    public func interrupt() async {
        isInterrupted = true
        wait.cutShort()
        await program?.stop(patience: .seconds(3))
    }

    // MARK: Talking

    private func ask(_ request: Request) throws {
        try program?.channel?.write.write(contentsOf: JSONEncoder().encode(request) + Data("\n".utf8))
    }

    private func next() async -> Event? {
        // The iterator leaves the actor while it waits, so it can't stay in the property meanwhile.
        guard var reading = events else { return nil }
        events = nil
        let event = await reading.next(isolation: self)
        events = reading
        return event
    }

    /// Blender ended, or it closed the channel and has to go. Returns when it is gone, and says why it is.
    private func gone() async -> FrameFailure {
        guard let program else { return isInterrupted ? .interrupted : .ended(.exited(0)) }
        if await program.end(within: .seconds(10)) == nil { await program.stop() }
        let ending = await program.end()
        self.program = nil
        events = nil
        return isInterrupted ? .interrupted : .ended(ending)
    }

    private func facts(_ event: Event) -> SceneFacts {
        var facts = SceneFacts()
        facts.program = event.blender.map { "Blender \($0)" }
        facts.engine = event.engine
        facts.width = event.width
        facts.height = event.height
        facts.isSizeOfEveryFile = event.sizeOfEveryFile ?? false
        facts.format = event.format
        facts.fps = event.fps
        facts.samples = event.samples
        facts.bitDepth = event.bitDepth
        facts.device = event.device
        facts.noiseThreshold = event.noiseThreshold
        facts.denoiser = event.denoiser
        facts.shutter = event.shutter
        facts.color = event.color
        (facts.look, facts.lookName) = (event.look, event.lookName)
        facts.folder = event.folder
        facts.files = event.files ?? []
        facts.frames = asked
        if asked == nil, let first = event.first, let last = event.last, first <= last {
            facts.frames = FrameSet(stride(from: first, through: last, by: max(1, event.step ?? 1)))
        }
        return facts
    }

    /// Lines that aren't ours are skipped. They can't come from the driver, so they mean nothing.
    ///
    /// It ends when the program does. A helper that the program started may keep the channel open for longer.
    private static func events(from program: ChildProcess) -> AsyncStream<Event> {
        AsyncStream { continuation in
            guard let handle = program.channel?.read else { return continuation.finish() }
            Thread.detachNewThread {
                var rest = Data()
                var buffer = [UInt8](repeating: 0, count: 64 << 10)
                while true {
                    var waiting = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let wasRunning = program.isRunning
                    let found = poll(&waiting, 1, 500)
                    // What it wrote before it ended is still there to read.
                    if found == 0 && !wasRunning { break }
                    if found == 0 || found < 0 && errno == EINTR { continue }
                    // `FileHandle.read` waits until the buffer is full. This returns with what there is.
                    let count = read(handle.fileDescriptor, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }
                    rest += buffer[..<count]
                    while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                        if let event = try? JSONDecoder().decode(
                            Event.self, from: rest[rest.startIndex..<end])
                        {
                            continuation.yield(event)
                        }
                        rest = Data(rest[(end + 1)...])
                    }
                }
                continuation.finish()
            }
        }
    }
}
