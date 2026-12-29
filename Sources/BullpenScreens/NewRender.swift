import BullpenCore
import BullpenProtocol
import Foundation

/// What somebody fills in on the New render screen. The job and the command that is shown come from the same values.
struct NewRender: Equatable {
    enum Source: String, CaseIterable {
        case blender, ffmpeg, command
        var title: String {
            switch self {
            case .blender: "Blender"
            case .ffmpeg: "ffmpeg"
            case .command: "Other command"
            }
        }
    }
    enum Priority: String, CaseIterable {
        case automatic, first, background, manual
        var title: String {
            switch self {
            case .automatic: "Automatic"
            case .first: "Run first"
            case .background: "Background"
            case .manual: "Manual"
            }
        }
        var detail: String {
            switch self {
            case .automatic:
                "Bullpen picks the best time. It runs alongside other jobs when the GPU and memory allow."
            case .first: "Starts after the current frame. The render that makes room goes on afterwards."
            case .background: "Pauses between frames for any other job, and resumes when the Mac is free."
            case .manual: "Stays where you put it. Automatic jobs are scheduled around it."
            }
        }
    }

    var source = Source.blender
    var scene = ""
    var frames = ""
    var testFrames = ""
    var firstFrames = ""
    /// Every nth frame before the ones in between. 1 is in sequence.
    var everyNth = 1
    var restInBackground = false
    /// The first picture of an image sequence. Its name says how the others are called.
    var firstPicture = ""
    var frameRate = "24"
    var audio = ""
    var video = ""
    var command = ""
    /// Where a command of your own runs.
    var directory = ""
    var folder = ""
    var priority = Priority.automatic
    /// With Manual.
    var place = Placement.byHand(.next)
    var waitsFor: JobID?
    var allowsPauses = true

    /// Something is missing or wrong. The sentence says what to do.
    struct Incomplete: Error, Equatable { var sentence: String }

    /// Whether the job renders frame by frame, so that it can be split, resumed and paused.
    var hasFrames: Bool { source == .blender || source == .command && command.contains("{frame") }

    /// Without any, there is no rest that could run later.
    var hasEarlyFrames: Bool {
        everyNth > 1 || ![testFrames, firstFrames].allSatisfy { $0.allSatisfy(\.isWhitespace) }
    }

    // MARK: The job

    func ask(_ sender: Sender, path: String) throws -> AddAsk {
        let (words, directory) = try program()
        let found = CommandLineText.found(words, path: path)
        var ask = AddAsk(command: found, directory: directory, environment: ["PATH": path], sender: sender)
        if source == .command, hasFrames { ask.frameCommand = found }
        let options = try options()
        ask.folder = options.folder
        ask.frames = options.frames
        ask.testFrames = options.testFrames
        ask.firstFrames = options.firstFrames
        ask.everyNth = options.everyNth
        ask.restInBackground = options.restInBackground ? true : nil
        ask.placement = placement
        ask.waitsFor = waitsFor.map { [$0] }
        ask.allowPauses = hasFrames && !allowsPauses ? false : nil
        return ask
    }

    /// The same job as a command. Nil until everything is filled in.
    func typed() throws -> String {
        let (words, directory) = try program()
        let options = try options()
        var line = ["bullpen", "add"]
        if let frames = options.frames { line += ["--frames", "\(frames)"] }
        if let frames = options.testFrames { line += ["--test-frames", "\(frames)"] }
        if let frames = options.firstFrames { line += ["--first-frames", "\(frames)"] }
        if let every = options.everyNth { line += ["--every", "\(every)"] }
        if options.restInBackground { line.append("--rest-in-background") }
        if let folder = options.folder { line += ["--to", folder] }
        if let placement { line += ["--priority", placement.description] }
        if let waitsFor { line += ["--after", "\(waitsFor)"] }
        if hasFrames, !allowsPauses { line.append("--no-pauses") }
        let text = (line + ["--"] + words).map(Self.shown).joined(separator: " ")
        // Only a command of your own depends on where it runs.
        return source == .command ? "cd \(Self.shown(directory)) && \(text)" : text
    }

    private var placement: Placement? {
        switch priority {
        case .automatic: nil
        case .first: .first
        case .background: .background
        case .manual: place
        }
    }

    private struct Options {
        var folder: String?
        var frames, testFrames, firstFrames: FrameSet?
        var everyNth: Int?
        var restInBackground = false
    }

    private func options() throws -> Options {
        guard hasFrames else { return Options() }
        func set(_ text: String, _ field: String) throws -> FrameSet? {
            guard !text.allSatisfy(\.isWhitespace) else { return nil }
            guard let frames = try? FrameSet(parsing: text), !frames.isEmpty else {
                throw Incomplete(sentence: "\(field) takes numbers such as 1-240, 1, 60, 120 or 1-100x10")
            }
            return frames
        }
        var options = Options(
            folder: folder.isEmpty ? nil : Self.whole(folder), frames: try set(frames, "Frames"),
            testFrames: try set(testFrames, "Test frames first"),
            firstFrames: try set(firstFrames, "Render these frames first"))
        options.everyNth = everyNth > 1 ? everyNth : nil
        options.restInBackground = restInBackground && hasEarlyFrames
        if source == .command {
            guard options.frames != nil else { throw Incomplete(sentence: "Say which frames to render") }
            guard options.folder != nil else { throw Incomplete(sentence: "Choose an output folder") }
        }
        return options
    }

    /// The program with its options, and the folder it runs in.
    private func program() throws -> ([String], String) {
        func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        switch source {
        case .blender:
            guard !scene.isEmpty else { throw Incomplete(sentence: "Choose a scene file") }
            let scene = Self.whole(scene)
            return (["blender", "-b", scene, "-a"], parent(scene))
        case .ffmpeg:
            guard !firstPicture.isEmpty else {
                throw Incomplete(sentence: "Choose the first picture of an image sequence")
            }
            guard let (pattern, number) = Self.sequence(Self.whole(firstPicture)) else {
                throw Incomplete(sentence: "The name of the first picture needs a number, such as 0001.png")
            }
            guard let rate = Double(frameRate), rate > 0, rate <= 1000 else {
                throw Incomplete(sentence: "Give the frames per second as a number, such as 24")
            }
            guard !video.isEmpty else { throw Incomplete(sentence: "Choose where to save the video") }
            let video = Self.whole(video)
            guard !FileManager.default.fileExists(atPath: video) else {
                throw Incomplete(
                    sentence: "There is a file with the name of the video already. Choose another name")
            }
            // Never over a file that is there. Players expect this pixel format.
            var words = ["ffmpeg", "-n", "-framerate", frameRate, "-start_number", number, "-i", pattern]
            if !audio.isEmpty { words += ["-i", Self.whole(audio)] }
            words += ["-pix_fmt", "yuv420p", video]
            return (words, parent(video))
        case .command:
            guard !command.allSatisfy(\.isWhitespace) else { throw Incomplete(sentence: "Type a command") }
            let words: [String]
            do throws(CommandLineText.Problem) { words = try CommandLineText.words(command) } catch {
                throw Incomplete(sentence: error.sentence)
            }
            guard !directory.isEmpty else { throw Incomplete(sentence: "Choose the folder it runs in") }
            return (words, Self.whole(directory))
        }
    }

    // MARK: Paths

    /// `shot/0012.png` belongs to `shot/%04d.png` and starts at 12.
    static func sequence(_ picture: String) -> (pattern: String, number: String)? {
        let name = (picture as NSString).lastPathComponent
        // Not the 2 of `jp2`.
        let stem = (name as NSString).deletingPathExtension
        guard let digits = stem.matches(of: /\d+/).last?.range, let number = Int(stem[digits]) else {
            return nil
        }
        let folder = (picture as NSString).deletingLastPathComponent
        // A percent sign means something to ffmpeg.
        func plain(_ text: some StringProtocol) -> String { String(text).replacing("%", with: "%%") }
        let ending = name.dropFirst(stem[..<digits.upperBound].count)
        let pattern = plain(stem[..<digits.lowerBound]) + "%0\(stem[digits].count)d" + plain(ending)
        return (plain(folder) + "/" + pattern, "\(number)")
    }

    static func whole(_ path: String) -> String {
        let path = (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        let clean = URL(filePath: path).standardized.path(percentEncoded: false)
        return clean.count > 1 && clean.hasSuffix("/") ? String(clean.dropLast()) : clean
    }

    /// Quoted for a shell, with `~` for the home folder where a shell reads it.
    private static func shown(_ word: String) -> String {
        let quoted = CommandLineText.quoted([word])
        let home = NSHomeDirectory()
        return quoted.hasPrefix(home + "/") ? "~" + quoted.dropFirst(home.count) : quoted
    }

    /// An app knows only the folders of macOS itself, and render programs are often in these.
    static func searchPath(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let known = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        return (known + ["/opt/homebrew/bin", "/usr/local/bin"].filter { !known.contains($0) })
            .joined(separator: ":")
    }

    /// The program that isn't on this Mac, if it is one that is easy to miss.
    func missingProgram(path: String) -> String? {
        guard source != .command else { return nil }
        let name = source.rawValue
        guard CommandLineText.found([name], path: path) == [name],
            !path.split(separator: ":").contains(where: {
                FileManager.default.isExecutableFile(atPath: "\($0)/\(name)")
            })
        else { return nil }
        return source == .blender
            ? "Blender isn't in the Applications folder. Under Other command, you can name its place"
            : "ffmpeg isn't installed on this Mac"
    }
}
