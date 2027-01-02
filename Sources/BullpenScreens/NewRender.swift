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
                "Runs alongside other jobs whenever the GPU and memory allow it."
            case .first: "Another render may pause after its current frame to make room for this job."
            case .background:
                "Pauses between frames whenever another job needs the Mac, and continues once it's free again."
            case .manual: "Stays exactly where you put it, and automatic jobs are scheduled around it."
            }
        }
    }

    var source = Source.blender
    var name = ""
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
    /// A second folder for finished frames.
    var copyTo = ""
    /// A command for the end of the job, as one line.
    var then = ""
    /// Whether the owner has chosen a place for jobs that name no folder.
    var hasUsualPlace = false
    var priority = Priority.automatic
    /// With Manual.
    var place = Placement.byHand(.next)
    var waitsFor: JobID?
    var allowsPauses = true
    /// Programs in these render frame by frame, too.
    var plugins: [PluginReport] = []
    /// From a preset or a job file, for options that have no field here.
    var further = JobOptions()
    /// From there too, for the fields about frames. A command in one piece has no such fields and still gets all of these.
    private var given = JobOptions()

    /// The earlier job that the form was filled in from.
    struct Origin: Equatable {
        var job: JobReport
        var again: JobReport.Again
        /// What the form said about the program then.
        fileprivate var program: [String] = []
    }
    private(set) var origin: Origin?
    /// Further jobs that the earlier one waits for.
    private(set) var alsoWaitsFor: [JobID] = []

    /// What is sent although no field shows it.
    var extras: JobOptions {
        var all = further
        guard !hasFrames else { return all }
        (all.to, all.copyTo, all.frames, all.testFrames) = (
            given.to, given.copyTo, given.frames, given.testFrames
        )
        (all.firstFrames, all.every) = (given.firstFrames, given.every)
        (all.restInBackground, all.noPauses) = (given.restInBackground, given.noPauses)
        return all
    }
    mutating func leaveOutExtras() {
        if !hasFrames { given = JobOptions() }
        further = JobOptions()
        alsoWaitsFor = []
    }

    /// Something is missing or wrong. The sentence says what to do.
    struct Incomplete: Error, Equatable { var sentence: String }

    /// Whether the job renders frame by frame, so that it can be split, resumed and paused.
    var hasFrames: Bool {
        source == .blender || hasFrameCommand || isBlenderCommand || plugin != nil
    }
    /// The plug-in that renders the command. A command for one frame needs none.
    var plugin: PluginReport? {
        guard source == .command, !hasFrameCommand, let words = try? CommandLineText.words(command) else {
            return nil
        }
        return plugins.first { $0.takes(words) }
    }
    private var hasFrameCommand: Bool { source == .command && command.contains("{frame") }
    /// Blender with options of its own. The scene knows its frames and its folder.
    private var isBlenderCommand: Bool {
        source == .command
            && (try? CommandLineText.words(command)).map(CommandLineText.isBlenderRender) == true
    }

    /// Without any, there is no rest that could run later.
    var hasEarlyFrames: Bool {
        everyNth > 1 || ![testFrames, firstFrames].allSatisfy { $0.allSatisfy(\.isWhitespace) }
    }

    // MARK: The job

    func ask(_ sender: Sender, path: String) throws -> AddAsk {
        let (words, directory) = try program()
        var ask: AddAsk
        if let origin {
            ask = origin.again.ask(
                like: origin.job.job, isProgramSame ? nil : words, in: isProgramSame ? nil : directory,
                path: path, sender: sender)
        } else {
            let found = CommandLineText.found(words, path: path)
            ask = AddAsk(command: found, directory: directory, environment: ["PATH": path], sender: sender)
            if hasFrameCommand { ask.frameCommand = found }
        }
        do { try options(in: directory).apply(to: &ask, in: ask.directory) } catch let problem as Problem {
            throw Incomplete(sentence: problem.message)
        }
        ask.waitsFor = jobsBefore.isEmpty ? nil : jobsBefore
        return ask
    }
    private var jobsBefore: [JobID] { (waitsFor.map { [$0] } ?? []) + alsoWaitsFor }

    /// The same job as a command. It fails until everything is filled in.
    func typed() throws -> String {
        let (program, directory) = try program()
        let options = try options(in: directory)
        func line(_ start: [String], _ options: JobOptions, after jobs: [JobID]) -> [String] {
            start + (options.name.map { ["--name", $0] } ?? []) + options.typed
                + jobs.flatMap { ["--after", "\($0)"] }
        }
        var words = ["--"] + program
        var start = line(["bullpen", "add"], options, after: jobsBefore)
        if let origin {
            let before = origin.again.waitsFor ?? []
            var options = options
            // The same command gets the same name on its own.
            if isProgramSame, options.name == origin.job.name { options.name = origin.again.options.name }
            if let changes = options.changes(from: origin.again.options(savingTo: options.to)),
                !jobsBefore.isEmpty || before.isEmpty
            {
                start = line(
                    ["bullpen", "again", "\(origin.job.job)"], changes,
                    after: jobsBefore == before ? [] : jobsBefore)
                if isProgramSame { words = [] }
            } else {
                // An option of the earlier job is gone, and `again` can only add some.
                start += (origin.again.variables ?? []).flatMap { ["--env", $0] }
                start += (origin.again.inputs ?? []).flatMap { ["--input", $0] }
            }
        }
        let text = (start + words).map(Self.shown).joined(separator: " ")
        if words.isEmpty { return text }
        // Only a command of your own depends on where it runs.
        return source == .command ? "cd \(Self.shown(directory)) && \(text)" : text
    }

    /// Everything but the program, with what came from a preset or a job file and has no field here.
    private func options(in directory: String) throws -> JobOptions {
        var options = try fields()
        guard hasFrames else { return options }
        options.to = folder.allSatisfy(\.isWhitespace) ? nil : Self.whole(folder, in: directory)
        options.copyTo = copyTo.allSatisfy(\.isWhitespace) ? nil : Self.whole(copyTo, in: directory)
        if hasFrameCommand {
            guard options.frames != nil else { throw Incomplete(sentence: "Say which frames to render") }
            guard options.to != nil || hasUsualPlace else {
                throw Incomplete(sentence: "Choose an output folder")
            }
        }
        return options
    }

    private func fields() throws -> JobOptions {
        func set(_ text: String, _ field: String) throws -> String? {
            guard !text.allSatisfy(\.isWhitespace) else { return nil }
            guard let frames = try? FrameSet(parsing: text), !frames.isEmpty else {
                throw Incomplete(sentence: "\(field) takes numbers such as 1-240, 1, 60, 120 or 1-100x10")
            }
            return "\(frames)"
        }
        var options = extras
        options.name = name.allSatisfy(\.isWhitespace) ? nil : name
        options.priority =
            switch priority {
            case .automatic: nil
            case .first: Placement.first.description
            case .background: Placement.background.description
            case .manual: place.description
            }
        options.then = then.allSatisfy(\.isWhitespace) ? nil : then
        guard hasFrames else { return options }
        options.frames = try set(frames, "Frames")
        options.testFrames = try set(testFrames, "Test frames first")
        options.firstFrames = try set(firstFrames, "Render these frames first")
        options.every = everyNth > 1 ? everyNth : nil
        options.restInBackground = restInBackground && hasEarlyFrames ? true : nil
        options.noPauses = allowsPauses ? nil : true
        return options
    }

    // MARK: Presets and job files

    /// What is filled in, for many jobs. The scene and the output folder are different for each.
    func preset() throws -> JobOptions {
        var options = try fields()
        options.name = nil
        return options
    }

    /// Fills in everything that a preset or a job file says, and empties the rest. The program stays.
    mutating func apply(_ options: JobOptions) {
        (frames, testFrames) = (options.frames ?? "", options.testFrames ?? "")
        (firstFrames, everyNth) = (options.firstFrames ?? "", options.every ?? 1)
        (restInBackground, allowsPauses) = (options.restInBackground == true, options.noPauses != true)
        if let name = options.name { self.name = name }
        if let to = options.to { folder = to }
        if let to = options.copyTo { copyTo = to }
        then = options.then ?? ""
        switch options.priority.flatMap({ Placement($0) }) {
        case .first?: priority = .first
        case .background?: priority = .background
        case .byHand(let place)?: (priority, self.place) = (.manual, .byHand(place))
        case .automatic?, nil: priority = .automatic
        }
        (further, given) = (options, options)
        (further.name, given.name) = (nil, nil)
        (further.command, further.to, further.frames, further.testFrames) = (nil, nil, nil, nil)
        (further.firstFrames, further.every, further.restInBackground) = (nil, nil, nil)
        (further.priority, further.noPauses, further.copyTo, further.then) = (nil, nil, nil, nil)
    }

    /// Fills in the whole form from a job file, which starts everything from its own folder.
    mutating func open(_ options: JobOptions, in directory: String) throws {
        do { try options.check() } catch let problem as Problem {
            throw Incomplete(sentence: problem.message)
        }
        var options = options
        options.to = options.to.map { JobOptions.whole($0, in: directory) }
        options.copyTo = options.copyTo.map { JobOptions.whole($0, in: directory) }
        if let line = options.command {
            let words: [String]
            do throws(CommandLineText.Problem) { words = try CommandLineText.words(line) } catch {
                throw Incomplete(sentence: error.sentence)
            }
            if words.count == 4, words[0] == "blender", words[1] == "-b", words[3] == "-a" {
                (source, scene) = (.blender, JobOptions.whole(words[2], in: directory))
            } else {
                (source, command, self.directory) = (.command, line, directory)
            }
        }
        apply(options)
    }

    /// Fills in the whole form from an earlier job. Frames that are there already stay where they are, so it may have
    /// another folder.
    mutating func fill(from job: JobReport, _ again: JobReport.Again, path: String) {
        func shown(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
        var options = again.options
        // Jobs with the same name count as tests of the same thing, so it stands there even if it's the usual one.
        options.name = job.name
        options.to = again.nextFolder ?? options.to
        if again.nextFolder != nil || again.isSavingFrames == true {
            options.copyTo = again.nextCopies ?? options.copyTo
        }
        let words = again.command
        if words.count == 4, ["-b", "--background"].contains(words[1]), words[2].hasSuffix(".blend"),
            ["-a", "--render-anim"].contains(words[3]),
            words[0] == "blender" || words[0] == CommandLineText.found(["blender"], path: path)[0]
        {
            (source, scene) = (.blender, shown(JobOptions.whole(words[2], in: again.directory)))
        } else if !fill(fromVideo: words, in: again.directory) {
            source = .command
            (command, directory) = (CommandLineText.quoted(words), shown(again.directory))
        }
        apply(options)
        (folder, copyTo) = (shown(folder), shown(copyTo))
        (waitsFor, alsoWaitsFor) = (again.waitsFor?.first, Array((again.waitsFor ?? []).dropFirst()))
        origin = Origin(job: job, again: again, program: programFields)
    }

    /// Only the command that this form makes itself. Any other one would lose something in its fields.
    private mutating func fill(fromVideo words: [String], in directory: String) -> Bool {
        var draft = self
        draft.source = .ffmpeg
        func value(after option: String, _ from: Int = 0) -> String? {
            words[from...].firstIndex(of: option).flatMap { $0 + 1 < words.count ? words[$0 + 1] : nil }
        }
        guard words.first == "ffmpeg", let rate = value(after: "-framerate"),
            let number = value(after: "-start_number").flatMap({ Int($0) }),
            let input = words.firstIndex(of: "-i"), let pattern = value(after: "-i"),
            let place = pattern.matches(of: /%0(\d{1,2})d/).last, let width = Int(place.1),
            let video = words.last
        else { return false }
        let digits = "\(number)"
        let padded = String(repeating: "0", count: max(0, width - digits.count)) + digits
        draft.firstPicture = pattern.replacingCharacters(in: place.range, with: padded)
            .replacing("%%", with: "%")
        (draft.frameRate, draft.video) = (rate, video)
        draft.audio = value(after: "-i", input + 1) ?? ""
        guard draft.videoCommand == words, directory == (video as NSString).deletingLastPathComponent else {
            return false
        }
        func shown(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
        (draft.firstPicture, draft.video) = (shown(draft.firstPicture), shown(draft.video))
        draft.audio = shown(draft.audio)
        self = draft
        return true
    }

    /// Everything that says which program runs, and where.
    private var programFields: [String] {
        [source.rawValue, scene, firstPicture, frameRate, audio, video, command, directory]
    }
    /// Whether that is still the one of the earlier job. Then it is sent exactly as it was.
    private var isProgramSame: Bool { origin?.program == programFields }

    /// Why the form has another folder than the earlier job, for as long as it is that one. Or that both may have the same
    /// one, if nobody knows a better one.
    var folderNote: String? {
        guard hasFrames, let origin else { return nil }
        let job = origin.job
        guard let next = origin.again.nextFolder else {
            let named = folder.allSatisfy(\.isWhitespace) ? nil : Self.whole(folder)
            // Another scene has a folder of its own. If one is named, the preview knows whether both have it.
            guard origin.again.isSavingFrames == true, named == nil, isProgramSame else { return nil }
            return
                "Job \(job.job) hasn't ended, so both jobs may save into the same folder unless you choose another one."
        }
        guard Self.whole(folder) == next else { return nil }
        guard job.hasEnded else {
            return "A new folder, because job \(job.job) hasn't ended and saves its frames in "
                + "\(job.folder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "the other one")."
        }
        let (isOne, copies) = (job.framesTotal == 1, origin.again.nextCopies)
        let what = "the \(isOne ? "image" : "frames") of job \(job.job)"
        guard let copies, Self.whole(copyTo) == copies else {
            return "A new folder, so that \(what) \(isOne ? "stays where it is" : "stay where they are")."
        }
        return "New folders, so that \(what) and \(isOne ? "its copy" : "their copies") stay where they are."
    }

    /// The whole job for a file in this folder. Whatever is in the folder too is named from there, so that the folder can
    /// move.
    func jobFile(in directory: String) throws -> JobOptions {
        let (words, runsIn) = try program()
        guard jobsBefore.isEmpty else {
            throw Incomplete(sentence: "A job file can't wait for a specific job, so set Wait for to None")
        }
        if priority == .manual, case .byHand(.after) = place {
            throw Incomplete(
                sentence: "A job file can't go behind a specific job, so choose another place in the queue")
        }
        guard source != .command || runsIn == directory else {
            throw Incomplete(sentence: "Save it in the folder that the command runs in")
        }
        func near(_ path: String) -> String {
            path.hasPrefix(directory + "/") ? String(path.dropFirst(directory.count + 1)) : path
        }
        var options = try options(in: runsIn)
        options.command = CommandLineText.quoted(source == .command ? words : words.map(near))
        options.to = options.to.map(near)
        options.copyTo = options.copyTo.map(near)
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
                throw Incomplete(sentence: "Choose the first frame of an image sequence")
            }
            guard let words = videoCommand else {
                throw Incomplete(sentence: "The first frame needs a numbered filename, such as 0001.png")
            }
            guard let rate = Double(frameRate), rate > 0, rate <= 1000 else {
                throw Incomplete(sentence: "Enter a frame rate, such as 24")
            }
            guard !video.isEmpty else { throw Incomplete(sentence: "Choose where to save the video") }
            let video = Self.whole(video)
            guard !FileManager.default.fileExists(atPath: video) else {
                throw Incomplete(
                    sentence: "There's already a file with that name, so choose another one")
            }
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

    /// `nil` if the first frame has no number in its name.
    private var videoCommand: [String]? {
        guard let (pattern, number) = Self.sequence(Self.whole(firstPicture)) else { return nil }
        // Never over a file that is there. Players expect this pixel format.
        var words = ["ffmpeg", "-n", "-framerate", frameRate, "-start_number", number, "-i", pattern]
        if !audio.isEmpty { words += ["-i", Self.whole(audio)] }
        return words + ["-pix_fmt", "yuv420p", Self.whole(video)]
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

    static func whole(_ path: String, in directory: String = "/") -> String {
        JobOptions.whole(path.trimmingCharacters(in: .whitespaces), in: directory)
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
            ? "Can't find Blender. Enter its path under Other command"
            : "Can't find ffmpeg. Enter its path under Other command"
    }
}
