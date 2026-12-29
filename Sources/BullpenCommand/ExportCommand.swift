import ArgumentParser
import BullpenCore
import BullpenPictures
import BullpenProtocol
import BullpenVideo
import Foundation

struct ExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export", abstract: "Make videos from finished frames.",
        discussion: """
            Works with any folder of frames, whoever rendered them, and uses the encoders that are built into macOS. Each
            video is opened again and counted before it gets its name.

              bullpen export ~/Renders/opening --fps 24 --format h264:1080p,prores

            Formats: h264, hevc (10-bit color) and prores (422 HQ). Sizes: 4k, 1080p or 720p after a colon. Without one, the
            video is as large as the frames.
            """)
    enum Missing: String, ExpressibleByArgument, CaseIterable { case `repeat` }

    @Argument(help: "The folder with the frames.") var folder: String
    @Option(
        name: .long, help: "The frames of the video, such as 1-240. Otherwise from the first to the last one."
    )
    var frames: String?
    @Option(name: .long, help: "Frames per second, such as 24 or 23.976. Known for frames from Blender.")
    var fps: Double?
    @Option(name: .long, help: "What stands in for missing frames: repeat holds the frame before.")
    var missing: Missing?
    @Option(name: .long, help: "An audio file. It starts with the first frame.") var audio: String?
    @Flag(name: .long, help: "If the audio is longer, it stops with the last frame.") var trimAudio = false
    @Flag(name: .long, help: "If the audio is longer, the last frame stays until it ends.")
    var holdLastFrame = false
    @Option(name: .long, help: "One or more formats, with a comma in between.") var format = "h264"
    @Option(name: .long, help: "Where the videos go. Otherwise next to the folder with the frames.") var to:
        String?
    @Option(name: .long, help: "What they are called. Format and size are added.") var name: String?
    @Option(name: .long, help: "Which frames, if the folder has several sequences, such as shot_####.png.")
    var sequence: String?
    @Flag(name: .long, help: "Replace videos of the same name.") var replace = false
    @OptionGroup var common: Common

    private struct Answer: Encodable {
        var videos: [VideoExport.Made]
        /// Missing ones, for which the frame before stands in.
        var framesRepeated: FrameSet?
    }

    func validate() throws {
        guard !(trimAudio && holdLastFrame) else {
            throw ValidationError("Choose --trim-audio or --hold-last-frame")
        }
    }

    func run() async throws {
        let path = JobOptions.whole(folder, in: FileManager.default.currentDirectoryPath)
        let job = await Self.job(for: path)
        let plan = try await plan(path, job)
        let style = Style.usual()
        let isShown = !common.json && isatty(STDERR_FILENO) == 1
        do {
            let export = try plan.export()
            let work = Task {
                try await export.run { done in
                    guard isShown else { return }
                    FileHandle.standardError.write(Data("\r\(done) of \(export.frames.count) frames".utf8))
                }
            }
            // Ctrl-C ends it properly, so that nothing half-finished stays on the drive.
            let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler { work.cancel() }
                source.resume()
                return source
            }
            defer { for source in signals { source.cancel() } }
            let made: [VideoExport.Made]
            do { made = try await work.value } catch  where work.isCancelled {
                if isShown { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
                throw Ended(code: 128 + SIGINT)
            }
            if isShown { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
            if common.json {
                let missing = plan.missing.isEmpty ? nil : FrameSet(plan.missing)
                return try printJSON(Answer(videos: made, framesRepeated: missing))
            }
            Out.line(Self.text(made, repeated: plan.missing, style))
        } catch let failure as VideoExport.Failure {
            if isShown { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
            throw Problem(.notPossibleNow, failure.description)
        }
    }

    private func plan(_ path: String, _ job: JobReport?) async throws -> ExportPlan {
        guard let all = FrameSequence.all(in: path) else {
            throw Problem(.notPossibleNow, "\(path.tilde) can't be opened, or isn't a folder")
        }
        guard let chosen = sequence.map({ name in all.first { $0.name == name } }) ?? all.first else {
            throw Problem(
                .badRequest,
                all.isEmpty
                    ? "There are no frames with a number in \(path.tilde)"
                    : "There is no \(sequence ?? ""). There is \(all.map(\.name).joined(separator: ", "))")
        }
        guard sequence != nil || all.count == 1 else {
            throw Problem(
                .badRequest,
                "There are several sequences: \(all.map(\.name).joined(separator: ", ")). Choose one with --sequence"
            )
        }
        guard let perSecond = fps ?? job?.details?.scene?.fps, let rate = FrameRate(perSecond) else {
            throw Problem(.badRequest, "Say how many frames make a second, such as --fps 24")
        }
        let wanted: [Int]
        if let frames {
            wanted = Array(try JobOptions.frames(frames, "--frames").frames)
        } else {
            wanted = chosen.frames.first.map { Array($0...chosen.frames.last!) } ?? []
        }
        let choices = try format.split(separator: ",").map { word in
            guard let choice = ExportPlan.Choice(typed: word.trimmingCharacters(in: .whitespaces)) else {
                throw Problem(
                    .badRequest,
                    "\"\(word)\" isn't a format. Use h264, hevc or prores, with a size such as h264:1080p")
            }
            return choice
        }
        var plan = ExportPlan(
            folder: path, sequence: chosen, wanted: wanted, rate: rate, choices: choices,
            target: to.map { JobOptions.whole($0, in: FileManager.default.currentDirectoryPath) }
                ?? (path as NSString).deletingLastPathComponent,
            name: name ?? (path as NSString).lastPathComponent)
        (plan.repeatsMissing, plan.replaces, plan.look) = (missing == .repeat, replace, job?.look)
        plan.audioEnd = trimAudio ? .trim : holdLastFrame ? .hold : nil
        if let audio {
            let file = JobOptions.whole(audio, in: FileManager.default.currentDirectoryPath)
            guard let facts = await AudioFacts.read(file) else {
                throw Problem(.badRequest, "\(file.tilde) has no audio that macOS can read")
            }
            (plan.audio, plan.audioFacts) = (file, facts)
        }
        return plan
    }

    /// What Bullpen knows about these frames, if it rendered them. The export works without it.
    private static func job(for folder: String) async -> JobReport? {
        let marks = MarkAsk(job: nil, folder: folder, sender: Caller.sender(as: nil))
        guard let job = try? await Service.ask(marks).job else { return nil }
        return try? await Service.ask(ShowAsk(job: job))
    }

    static func text(_ made: [VideoExport.Made], repeated: [Int], _ style: Style) -> String {
        var lines = made.map { one in
            let sound = one.audioSeconds == nil ? "" : ", with audio"
            return "\(style.good("Exported"))  \(one.file.tilde)\n"
                + style.dim(
                    "          \(one.format.title), \(one.width) × \(one.height), \(Words.count(one.frames, "frame")), \(Self.seconds(one.seconds))\(sound), \(Words.disk(one.bytes))"
                )
        }
        if !repeated.isEmpty { lines.append("The frame before stands in for \(FrameSet(repeated)).") }
        return lines.joined(separator: "\n")
    }
    static func seconds(_ seconds: Double) -> String {
        "\(seconds.formatted(.number.precision(.fractionLength(1)))) s"
    }
}
