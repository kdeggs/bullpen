import BullpenCore
import BullpenMac
import Foundation

/// Keeps one render program open and asks it for frames, through a driver that speaks lines of JSON over file
/// descriptors 3 and 4. `docs/plugins.md` describes every message.
public actor DriverWorker: FrameWorker {
    private struct Event: Decodable {
        var event: String
        var frame: Int?
        var sample: Int?
        var samples: Int?
        var files: [String]?
        var message: String?
        /// Its name and version, such as "Sample 1.0".
        var program: String?
        /// Only the version, from the driver for Blender.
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
        /// These three only come from the driver for Blender.
        var outside: [String]?
        var unbaked: [String]?
        var lacksGPU: Bool?

        /// Reads a line. One that isn't a message means nothing, because it can't come from a driver.
        static func read(_ line: Data) -> Event? {
            do { return try JSONDecoder().decode(Event.self, from: line) } catch {
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    return isBroken(line)
                        ? Event(event: unreadable, message: "The driver sent an answer that isn't valid JSON")
                        : nil
                }
                if let event = object["event"], !(event is String) {
                    return Event(event: unreadable, message: "The driver sent an event without a name")
                }
                guard
                    let name = object["event"] as? String, ["ready", "wrote", "failed"].contains(name)
                else { return nil }
                // Without an answer, the job would wait for one forever.
                let place =
                    ((error as? DecodingError).flatMap(Self.place) ?? Self.fraction(in: object))
                    .map { " for \($0)" } ?? ""
                return Event(
                    event: unreadable, message: "The driver sent \"\(name)\" with a wrong value\(place)")
            }
        }
        static let unreadable = "unreadable"

        /// Whether this was meant as an answer. Any other line may come from something that the program started.
        private static func isBroken(_ line: Data) -> Bool {
            let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
            let text = line.starts(with: mark) ? line.dropFirst(3) : line
            let start = text.first { !" \t".utf8.contains($0) }
            return start == UInt8(ascii: "{") && line.range(of: Data("progress".utf8)) == nil
        }

        /// The first whole number that isn't one. The error doesn't say which it was.
        private static func fraction(in object: [String: Any]) -> String? {
            let whole = [
                "frame", "sample", "samples", "first", "last", "step", "width", "height", "bitDepth",
            ]
            return whole.first { key in
                (object[key] as? Double).map { $0.rounded() != $0 || abs($0) > 1e15 } ?? false
            }
        }

        private static func place(of error: DecodingError) -> String? {
            switch error {
            case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
                context.codingPath.first?.stringValue
            default: nil
            }
        }
    }
    private struct Request: Encodable {
        var `do`: String
        var frame: Int?
        var into: String?
    }

    /// A file the driver leaves next to the frame when all of it is saved. If the service is gone by then, the next one
    /// knows that it can use the frame.
    public static let finishedMark = ".finished"

    /// What people call the program.
    private let name: String
    private var setup: ChildProcess.Setup
    private let asked: FrameSet?
    private let patience: Duration
    private var isInterrupted = false
    private let wait = DriveWork.Wait()
    private var events: AsyncStream<Event>.Iterator?
    public private(set) var program: ChildProcess?

    /// - Parameters:
    ///   - setup: Starts the program with its driver.
    ///   - name: What people call the program, for sentences about it.
    ///   - frames: The ones that somebody asked for. Without any, the scene decides.
    ///   - patience: How long the program may take to quit after its last frame.
    public init(
        _ setup: ChildProcess.Setup, name: String, frames: FrameSet?, patience: Duration = .seconds(20)
    ) {
        self.setup = setup
        self.name = name
        self.patience = patience
        asked = frames
        self.setup.hasChannel = true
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
            case "ready": return try facts(event)
            case "failed":
                throw FrameFailure.impossible(Self.line(event.message) ?? "\(name) can't render this scene")
            case Event.unreadable: throw FrameFailure.impossible(event.message ?? "")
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
            if event.event == Event.unreadable { throw FrameFailure.failed(event.message ?? "") }
            // It renders one frame at a time, so an answer without a number is about this one.
            guard event.frame ?? frame == frame else { continue }
            switch event.event {
            case "progress":
                // More samples than anybody renders would be a mistake of the driver, and a trap for whoever calculates.
                if let done = event.sample, let total = event.samples, 1...1_000_000_000 ~= total {
                    progress(min(total, max(0, done)), total)
                }
            case "wrote": return
            case "failed": throw FrameFailure.failed(Self.line(event.message) ?? "\(name) didn't say why")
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

    /// The program ended, or it closed the channel and has to go. Returns when it is gone, and says why it is.
    private func gone() async -> FrameFailure {
        guard let program else { return isInterrupted ? .interrupted : .ended(.exited(0)) }
        if await program.end(within: .seconds(10)) == nil { await program.stop() }
        let ending = await program.end()
        self.program = nil
        events = nil
        return isInterrupted ? .interrupted : .ended(ending)
    }

    /// Not the invisible signs that join letters or emoji, because names have those.
    private static func isControl(_ sign: Unicode.Scalar) -> Bool {
        [.control, .lineSeparator, .paragraphSeparator].contains(sign.properties.generalCategory)
    }

    /// Text from a driver, as people may see it in a terminal: one line of a reasonable length, without codes that
    /// change how the terminal behaves.
    private static func line(_ text: String?) -> String? {
        guard let text else { return nil }
        let clean = text.unicodeScalars.map {
            isControl($0) ? " " : Character($0)
        }
        let line = String(clean.prefix(1024)).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    /// Files of a scene that are watched for changes. They are read with every look at the job.
    private let mostFiles = 20_000

    private func facts(_ event: Event) throws -> SceneFacts {
        func size(_ number: Int?, atMost most: Int = 1_000_000) -> Int? {
            number.flatMap { 1...most ~= $0 ? $0 : nil }
        }
        var facts = SceneFacts()
        facts.program = Self.line(event.program) ?? event.blender.map { "Blender \($0)" }
        facts.engine = Self.line(event.engine)
        facts.width = size(event.width)
        facts.height = size(event.height)
        facts.isSizeOfEveryFile = event.sizeOfEveryFile ?? false
        facts.format = Self.line(event.format)
        facts.fps = event.fps.flatMap { $0 > 0 && $0 <= 1000 ? $0 : nil }
        facts.samples = size(event.samples, atMost: 1_000_000_000)
        facts.bitDepth = size(event.bitDepth)
        facts.device = Self.line(event.device)
        facts.noiseThreshold = event.noiseThreshold.flatMap { 0...1000 ~= $0 ? $0 : nil }
        facts.denoiser = Self.line(event.denoiser)
        facts.shutter = event.shutter.flatMap { 0...1000 ~= $0 ? $0 : nil }
        facts.color = Self.line(event.color)
        // Only from the folder that is meant for it, because it is looked for with every look at the job.
        if let look = event.look, let folder = setup.environment["BULLPEN_LOOKS"],
            (look as NSString).standardizingPath.hasPrefix((folder as NSString).standardizingPath + "/")
        {
            (facts.look, facts.lookName) = (look, Self.line(event.lookName))
        }
        // They end up in sentences, so a few are enough.
        func some(_ lines: [String]?) -> [String]? {
            let found = (lines ?? []).prefix(1000).compactMap(Self.line)
            return found.isEmpty ? nil : found
        }
        (facts.otherFolders, facts.unbaked) = (some(event.outside), some(event.unbaked))
        facts.lacksGPU = event.lacksGPU == true ? true : nil
        // Any other one would begin wherever this service runs.
        facts.folder = event.folder.flatMap {
            $0.hasPrefix("/") && !$0.unicodeScalars.contains(where: Self.isControl) ? $0 : nil
        }
        var bytes = 0
        facts.files = Array(
            (event.files ?? []).filter { $0.hasPrefix("/") }.prefix(mostFiles).prefix {
                bytes += $0.utf8.count
                return bytes <= 2_000_000
            })
        facts.frames = asked
        if asked == nil, let first = event.first, let last = event.last, first <= last,
            [first, last].allSatisfy({ -FrameSet.frameNumberLimit...FrameSet.frameNumberLimit ~= $0 })
        {
            let step = max(1, event.step ?? 1)
            // A longer list couldn't be read back from the queue file, and neither could any other job in it.
            guard (last - first) / step < FrameSet.frameLimit else {
                throw FrameFailure.impossible(
                    "The scene has more than \(FrameSet.frameLimit.formatted(.number.locale(.init(identifier: "en_US")))) frames. Say which ones to render"
                )
            }
            facts.frames = FrameSet(stride(from: first, through: last, by: step))
        }
        return facts
    }

    /// In bytes. The files of a large scene take 2 MB.
    private static let longestLine = 16 << 20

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
                    // Only in what is new, because a line can come in many parts.
                    var searched = rest.endIndex
                    rest += buffer[..<count]
                    while let end = rest[searched...].firstIndex(of: UInt8(ascii: "\n")) {
                        if let event = Event.read(rest[rest.startIndex..<end]) { continuation.yield(event) }
                        rest = Data(rest[(end + 1)...])
                        searched = rest.startIndex
                    }
                    if rest.count > longestLine {
                        continuation.yield(
                            Event(event: Event.unreadable, message: "The driver sent a line that is too long")
                        )
                        break
                    }
                }
                continuation.finish()
            }
        }
    }
}
