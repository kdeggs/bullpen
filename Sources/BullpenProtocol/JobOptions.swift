import BullpenCore
import Foundation

/// How a job should render, by the names that the options of `bullpen add` have.
///
/// A preset holds these under a name. A job file, kept with the project, holds them with the command. Everything is
/// written the way it is typed, so that people can read and change it.
public struct JobOptions: Codable, Hashable, Sendable {
    /// Only in a job file.
    public var command: String?
    public var name: String?
    /// The output folder. One that isn't whole starts where the job runs, or beside the job file.
    public var to: String?
    public var frames: String?
    public var testFrames: String?
    public var firstFrames: String?
    public var every: Int?
    public var restInBackground: Bool?
    /// A second folder for finished frames.
    public var copyTo: String?
    /// A command for the end of the job, as one line.
    public var then: String?
    public var priority: String?
    public var estimate: String?
    public var memory: String?
    public var cpu: Bool?
    public var gpu: Bool?
    public var noPauses: Bool?
    public var replace: Bool?
    public var note: String?

    public init() {}

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case command, name, to, frames
        case testFrames = "test-frames"
        case firstFrames = "first-frames"
        case every
        case copyTo = "copy-to"
        case then
        case restInBackground = "rest-in-background"
        case priority, estimate, memory, cpu, gpu
        case noPauses = "no-pauses"
        case replace, note
    }

    public var isEmpty: Bool { self == JobOptions() }

    /// These, and what `others` say about everything that is left open here.
    public func over(_ others: JobOptions?) -> JobOptions {
        guard let others else { return self }
        var both = self
        both.command = command ?? others.command
        both.name = name ?? others.name
        both.to = to ?? others.to
        both.frames = frames ?? others.frames
        both.testFrames = testFrames ?? others.testFrames
        both.firstFrames = firstFrames ?? others.firstFrames
        both.every = every ?? others.every
        both.restInBackground = restInBackground ?? others.restInBackground
        both.copyTo = copyTo ?? others.copyTo
        both.then = then ?? others.then
        both.priority = priority ?? others.priority
        both.estimate = estimate ?? others.estimate
        both.memory = memory ?? others.memory
        // Only one of the two can be set, so whoever named either of them has decided about both.
        if cpu == nil, gpu == nil { (both.cpu, both.gpu) = (others.cpu, others.gpu) }
        both.noPauses = noPauses ?? others.noPauses
        both.replace = replace ?? others.replace
        both.note = note ?? others.note
        return both
    }

    /// The same as options of a command.
    public var typed: [String] {
        var words: [String] = []
        func add(_ option: String, _ value: String?) { if let value { words += ["--" + option, value] } }
        func add(_ option: String, _ isOn: Bool?) { if isOn == true { words.append("--" + option) } }
        add("frames", frames)
        add("test-frames", testFrames)
        add("first-frames", firstFrames)
        add("every", every.map(String.init))
        add("rest-in-background", restInBackground)
        add("to", to)
        add("copy-to", copyTo)
        add("then", then)
        add("priority", priority)
        add("estimate", estimate)
        add("memory", memory)
        add("cpu", cpu)
        add("gpu", gpu)
        add("no-pauses", noPauses)
        add("replace", replace)
        add("note", note)
        return words
    }

    // MARK: Files

    /// Reads a job file. A word that means nothing here is named, because it is usually a typing mistake.
    public init(file: Data) throws {
        let object = try? JSONSerialization.jsonObject(with: file)
        guard let entries = object as? [String: Any] else {
            throw Problem(.badRequest, "It isn't a job file. That is JSON, such as {\"frames\": \"1-240\"}")
        }
        let known = CodingKeys.allCases.map(\.rawValue)
        if let unknown = entries.keys.sorted().first(where: { !known.contains($0) }) {
            throw Problem(
                .badRequest,
                "There is no option \"\(unknown)\". A job file can have \(known.joined(separator: ", "))")
        }
        do { self = try JSONDecoder().decode(JobOptions.self, from: file) } catch DecodingError.typeMismatch(
            let type, let place)
        {
            let name = place.codingPath.last?.stringValue ?? "An option"
            let wanted =
                type == Bool.self
                ? "true or false" : type == Int.self ? "a number" : "text in quotation marks"
            throw Problem(.badRequest, "\(name) takes \(wanted)")
        } catch { throw Problem(.badRequest, "It isn't a job file: \(error.localizedDescription)") }
    }

    public var file: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self) + Data("\n".utf8)
        }
    }

    // MARK: The job

    /// Puts everything that is said here into a job.
    ///
    /// - Parameter directory: Where an output folder that isn't whole starts.
    public func apply(to ask: inout AddAsk, in directory: String) throws {
        guard !(cpu == true && gpu == true) else {
            throw Problem(.badRequest, "Choose either --cpu or --gpu")
        }
        func set(_ text: String?, _ option: String) throws -> FrameSet? {
            try text.map { try Self.frames($0, option) }
        }
        ask.name = name
        ask.folder = to.map { Self.whole($0, in: directory) }
        ask.copyTo = copyTo.map { Self.whole($0, in: directory) }
        // An empty one takes back what a file or a preset says.
        if let then, !then.allSatisfy(\.isWhitespace) {
            do throws(CommandLineText.Problem) { ask.afterwards = try CommandLineText.words(then) } catch {
                throw Problem(.badRequest, "--then: \(error.sentence)")
            }
        }
        ask.frames = try set(frames, "--frames")
        ask.testFrames = try set(testFrames, "--test-frames")
        ask.firstFrames = try set(firstFrames, "--first-frames")
        if let every {
            guard 2...10_000 ~= every else {
                throw Problem(.badRequest, "Every nth frame takes a number from 2 to 10,000, such as 10")
            }
            ask.everyNth = every
        }
        guard restInBackground != true || testFrames != nil || firstFrames != nil || every != nil else {
            throw Problem(.badRequest, "Say which frames come first, so that Bullpen knows what the rest is")
        }
        ask.restInBackground = restInBackground == true ? true : nil
        ask.expectedSeconds = try estimate.map(Self.seconds)
        ask.memoryBytes = try memory.map(Self.memory)
        ask.placement = try priority.map(Self.placement)
        ask.workload = cpu == true ? .cpu : gpu == true ? .gpu : nil
        ask.allowPauses = noPauses == true ? false : nil
        ask.replaces = replace == true ? true : nil
        ask.note = note
    }

    /// Says what is wrong before somebody uses it.
    @discardableResult
    public func check() throws -> AddAsk {
        var ask = AddAsk(command: [], directory: "/", environment: [:], sender: Sender(name: ""))
        try apply(to: &ask, in: "/")
        return ask
    }

    public func checkPreset() throws {
        guard command == nil, name == nil else {
            throw Problem(.badRequest, "A preset is for many jobs, so it has no command and no job name")
        }
        guard !isEmpty else { throw Problem(.badRequest, "A preset needs at least one option") }
        if case .byHand(.after)? = try check().placement {
            throw Problem(
                .badRequest, "A preset can't stand behind one job. Choose the place when you add a job")
        }
    }

    /// A command whose program is a file beside something, such as `./done.sh`, with the whole path of it.
    public static func whole(command: String, in directory: String) -> String {
        guard var words = try? CommandLineText.words(command), let program = words.first,
            program.hasPrefix("./") || program.hasPrefix("../")
        else { return command }
        words[0] = whole(program, in: directory)
        return CommandLineText.quoted(words)
    }
    public static func whole(_ path: String, in directory: String) -> String {
        let path = (path as NSString).expandingTildeInPath
        let whole = path.hasPrefix("/") ? path : directory + "/" + path
        let clean = URL(filePath: whole).standardized.path(percentEncoded: false)
        return clean.count > 1 && clean.hasSuffix("/") ? String(clean.dropLast()) : clean
    }
    public static func frames(_ text: String, _ option: String) throws -> FrameSet {
        guard let frames = try? FrameSet(parsing: text), !frames.isEmpty else {
            throw Problem(.badRequest, "\(option) takes frames such as 1-240, 1,60,120 or 1-100x10")
        }
        return frames
    }
    public static func memory(_ text: String) throws -> Int64 {
        guard let bytes = TypedAmount.bytes(text, step: 1024), bytes > 0 else {
            throw Problem(.badRequest, "\"\(text)\" isn't an amount of memory. Use something like 18GB")
        }
        return bytes
    }
    public static func seconds(_ text: String) throws -> Double {
        guard let seconds = TypedAmount.seconds(text), seconds > 0 else {
            throw Problem(.badRequest, "\"\(text)\" isn't a time. Use something like 40s, 9m or 1h30m")
        }
        return seconds
    }
    public static func placement(_ text: String) throws -> Placement {
        guard let placement = Placement(text) else {
            throw Problem(
                .badRequest,
                "\"\(text)\" isn't a priority. Use first, next, background, after:<job>, hold or automatic")
        }
        return placement
    }
}

public struct Preset: Codable, Hashable, Sendable {
    public var name: String
    public var options: JobOptions
    public init(name: String, options: JobOptions) {
        self.name = name
        self.options = options
    }
}

/// The saved presets, by name. With a name and options, that one is saved first, and with only a name it is deleted.
public struct PresetsAsk: Ask {
    public static let name = "presets"
    public var preset: String?
    public var options: JobOptions?
    public init(preset: String? = nil, options: JobOptions? = nil) {
        self.preset = preset
        self.options = options
    }

    public struct Answer: Codable, Hashable, Sendable {
        public var presets: [Preset]
        public init(presets: [Preset]) { self.presets = presets }
    }
}
