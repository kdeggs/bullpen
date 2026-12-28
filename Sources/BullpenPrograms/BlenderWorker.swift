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
    }
    private struct Request: Encodable {
        var `do`: String
        var frame: Int?
        var into: String?
    }

    private let setup: ChildProcess.Setup
    private let asked: FrameSet?
    private var events: AsyncStream<Event>.Iterator?
    public private(set) var program: ChildProcess?

    /// - Parameter driver: The path of the driver script.
    public init(
        _ command: BlenderCommand, driver: String, directory: String, environment: [String: String],
        log: String
    ) {
        setup = ChildProcess.Setup(
            command: command.driven(by: driver), directory: directory, environment: environment, log: log,
            hasChannel: true)
        asked = command.frames
    }

    public func open() async throws -> SceneFacts {
        let program = try ChildProcess(setup)
        self.program = program
        events = Self.events(from: program.channel!.read).makeAsyncIterator()
        while let event = await next() {
            switch event.event {
            case "ready": return facts(event)
            case "failed": throw FrameFailure.impossible(event.message ?? "Blender can't render this scene")
            default: continue
            }
        }
        throw FrameFailure.ended(await gone())
    }

    public func render(
        _ frame: Int, into folder: String, progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> [String] {
        guard program != nil else { throw FrameFailure.ended(.exited(0)) }
        do {
            try ask(Request(do: "render", frame: frame, into: folder))
        } catch {
            throw FrameFailure.ended(await gone())
        }
        while let event = await next() {
            guard event.frame == frame else { continue }
            switch event.event {
            case "progress":
                if let done = event.sample, let total = event.samples { progress(done, total) }
            case "wrote": return event.files ?? []
            case "failed": throw FrameFailure.failed(event.message ?? "Blender didn't say why")
            default: continue
            }
        }
        throw FrameFailure.ended(await gone())
    }

    public func close() async {
        guard let program else { return }
        try? ask(Request(do: "quit"))
        try? program.channel?.write.close()
        if await program.end(within: .seconds(20)) == nil { await program.stop() }
        self.program = nil
        events = nil
    }

    public func abort() async { await program?.stop(patience: .seconds(3)) }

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

    /// The channel is closed, so Blender is ending. If it only closed the channel, it has to go.
    private func gone() async -> ChildProcess.Ending {
        guard let program else { return .exited(0) }
        if await program.end(within: .seconds(10)) == nil { await program.stop() }
        self.program = nil
        events = nil
        return await program.end()
    }

    private func facts(_ event: Event) -> SceneFacts {
        var facts = SceneFacts()
        facts.program = event.blender.map { "Blender \($0)" }
        facts.engine = event.engine
        facts.width = event.width
        facts.height = event.height
        facts.format = event.format
        facts.fps = event.fps
        facts.samples = event.samples
        facts.folder = event.folder
        facts.files = event.files ?? []
        facts.frames = asked
        if asked == nil, let first = event.first, let last = event.last, first <= last {
            facts.frames = FrameSet(stride(from: first, through: last, by: max(1, event.step ?? 1)))
        }
        return facts
    }

    /// Lines that aren't ours are skipped. They can't come from the driver, so they mean nothing.
    private static func events(from handle: FileHandle) -> AsyncStream<Event> {
        AsyncStream { continuation in
            Thread.detachNewThread {
                var rest = Data()
                var buffer = [UInt8](repeating: 0, count: 64 << 10)
                while true {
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
