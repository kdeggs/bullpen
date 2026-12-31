import AVFoundation
import BullpenCore
import BullpenFrames
import BullpenPictures
import BullpenProtocol
import BullpenVideo
import Foundation
import Observation

/// What somebody fills in to make videos, and how far they are. It goes on while they look at another screen.
@MainActor @Observable
final class VideoExporting {
    let title: String
    var folder: String { didSet { if folder != oldValue { Task { await lookAtFrames() } } } }
    var frames = ""
    var fps: String
    /// Nobody should find out in the finished video that some of its frames stand still.
    var repeatsMissing = false
    var audio: String { didSet { if audio != oldValue { Task { await lookAtAudio() } } } }
    var audioEnd = ExportPlan.AudioEnd.trim
    /// One line for each format: whether it is wanted, and how large.
    struct Line: Identifiable, Equatable {
        var format: VideoFormat
        var isOn: Bool
        var size: VideoSize.Name
        var id: VideoFormat { format }
    }
    var lines = [
        Line(format: .h264, isOn: true, size: .hd), Line(format: .hevc, isOn: false, size: .original),
        Line(format: .prores, isOn: false, size: .original),
    ]
    var target: String { didSet { if target != oldValue { Task { await lookAtDrive() } } } }
    var name: String
    var replaces = false
    /// Of the scene as it is now, not as it was when somebody opened the form.
    private(set) var look: String?
    /// The name of one frame of the job. A folder can hold the frames of several shots.
    private var known: String?
    /// The name of the one that somebody chose.
    var sequence: String? { didSet { if sequence != oldValue { Task { await lookAtFrames() } } } }

    private(set) var sequences: [FrameSequence]?
    private var hasLooked = false
    /// Whose range stands in `frames`, so that somebody can empty the field.
    private var filledFor: String?
    private(set) var frameSize: (width: Int, height: Int)?
    private(set) var audioFacts: AudioFacts?
    private(set) var levels: [Float] = []
    private(set) var freeBytes: Int64?
    /// How many frames are done, while it exports.
    private(set) var done: Int?
    private(set) var made: [VideoExport.Made] = []
    private(set) var repeated: [Int] = []
    var problem: String?
    private var task: Task<Void, Never>?

    /// The folder whose scene says the frame rate, if one does. A wrong rate would only be noticed in the video.
    private let ratedFolder: String?
    var knowsRate: Bool { ratedFolder == folder }

    init(_ job: JobReport) {
        title = job.name
        ratedFolder = job.details?.scene?.fps == nil ? nil : Wording.path(job.folder ?? "")
        let path = job.folder ?? ""
        folder = Wording.path(path)
        fps = job.details?.scene?.fps.map { Wording.threshold($0) } ?? "24"
        name = (path as NSString).lastPathComponent
        target = Wording.path((path as NSString).deletingLastPathComponent)
        audio = Self.audio(for: path)
        if let wanted = job.details?.frames, let first = wanted.first, let last = wanted.last {
            frames = "\(FrameSet(ranges: [first...last]))"
        }
        refresh(job)
    }

    /// Takes over what has changed since: the scene, and with it how its light looks.
    func refresh(_ job: JobReport) {
        if look != job.look { look = job.look }
        let file = job.latestFrame?.file.map { ($0 as NSString).lastPathComponent }
        if let file, known != file { known = file }
    }

    private static func key(_ folder: String) -> String { "audio " + NewRender.whole(folder) }
    /// The audio that somebody chose for these frames last.
    static func audio(for folder: String) -> String {
        UserDefaults.standard.string(forKey: key(folder)) ?? ""
    }
    static func keep(_ audio: String, for folder: String) {
        UserDefaults.standard.set(audio.allSatisfy(\.isWhitespace) ? nil : audio, forKey: key(folder))
    }

    // MARK: What is there

    func lookAtFrames() async {
        let path = NewRender.whole(folder)
        let (sequence, known) = (sequence, known)
        let (found, size) = await Task.detached { () -> ([FrameSequence]?, (width: Int, height: Int)?) in
            let found = FrameSequence.all(in: path)
            let one = Self.chosen(found, sequence, known)
            let first = one.flatMap { one in one.frames.first.flatMap { one.files[$0] } }
            return (found, first.flatMap { PictureFile.size((path as NSString).appendingPathComponent($0)) })
        }.value
        guard path == NewRender.whole(folder), sequence == self.sequence else { return }
        (sequences, frameSize, hasLooked) = (found, size, true)
        let sizes = ExportScreen.sizes(frameSize)
        for index in lines.indices where !sizes.contains(lines[index].size) { lines[index].size = .original }
        let place = "\(path) \(chosen?.name ?? "")"
        defer { filledFor = place }
        if frames.isEmpty, filledFor != place, let all = chosen?.frames, let first = all.first,
            let last = all.last
        {
            frames = "\(FrameSet(ranges: [first...last]))"
        }
    }

    /// The sequence that the videos are made of. `nil` if there are several and nobody has said which.
    var chosen: FrameSequence? { Self.chosen(sequences, sequence, known) }
    private nonisolated static func chosen(
        _ all: [FrameSequence]?, _ sequence: String?, _ known: String?
    ) -> FrameSequence? {
        guard let all else { return nil }
        if let one = all.first(where: { $0.name == sequence }) { return one }
        if let known, let one = all.first(where: { $0.files.values.contains(known) }) { return one }
        return all.count == 1 ? all[0] : nil
    }

    /// Another shot has other frames. The one that stands there already keeps what somebody has typed.
    func choose(_ name: String) {
        guard name != chosen?.name else { return }
        (sequence, frames) = (name, "")
    }

    /// The drive that the videos go to, which can be another one than that of the frames.
    func lookAtDrive() async {
        let path = NewRender.whole(target)
        let free = await Task.detached { () -> Int64? in
            var place = URL(filePath: path, directoryHint: .isDirectory).standardized
            // The folder may not be there yet. Then the one that it will be in counts, but never past a drive.
            while !FileManager.default.fileExists(atPath: place.path), place.pathComponents.count > 1 {
                guard place.deletingLastPathComponent().path != "/Volumes" else { return nil }
                place.deleteLastPathComponent()
            }
            let values = try? place.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return values?.volumeAvailableCapacity.map(Int64.init)
        }.value
        if path == NewRender.whole(target) { freeBytes = free }
    }

    func lookAtAudio() async {
        let path = audio.allSatisfy(\.isWhitespace) ? nil : NewRender.whole(audio)
        (audioFacts, levels) = (nil, [])
        guard let path else { return }
        let facts = await AudioFacts.read(path)
        guard path == NewRender.whole(audio) else { return }
        audioFacts = facts
        let levels = await Task.detached { await AudioFacts.levels(path, parts: 120) }.value
        if path == NewRender.whole(audio) { self.levels = levels ?? [] }
    }

    /// The first file, to show what this is about.
    var firstFile: String? {
        guard let one = chosen, let first = one.frames.first, let file = one.files[first] else {
            return nil
        }
        return (NewRender.whole(folder) as NSString).appendingPathComponent(file)
    }
    var pictureKey: Pictures.Key? {
        firstFile.map { .init(path: $0, at: Pictures.saved($0), side: 480, look: look) }
    }

    // MARK: What it comes to

    struct Incomplete: Error { var sentence: String }

    func plan() throws -> ExportPlan {
        guard hasLooked else { throw Incomplete(sentence: "Reading the frames") }
        guard let sequence = chosen else {
            throw Incomplete(
                sentence: sequences?.isEmpty == false
                    ? "This folder has several image sequences. Choose one"
                    : "No numbered frames in this folder")
        }
        guard let perSecond = Double(fps.replacing(",", with: ".")), let rate = FrameRate(perSecond) else {
            throw Incomplete(sentence: "Enter a frame rate, such as 24 or 23.976")
        }
        let wanted: FrameSet
        if frames.allSatisfy(\.isWhitespace), let first = sequence.frames.first,
            let last = sequence.frames.last
        {
            wanted = FrameSet(first...last)
        } else {
            guard let typed = try? FrameSet(parsing: frames), !typed.isEmpty else {
                throw Incomplete(sentence: "Enter a frame range, such as 1-240")
            }
            wanted = typed
        }
        var plan = ExportPlan(
            folder: NewRender.whole(folder), sequence: sequence, wanted: Array(wanted.frames), rate: rate,
            choices: lines.filter(\.isOn).map { .init($0.format, $0.size) }, target: NewRender.whole(target),
            name: name)
        (plan.repeatsMissing, plan.look, plan.replaces) = (repeatsMissing, look, replaces)
        if !audio.allSatisfy(\.isWhitespace) {
            guard let audioFacts else {
                throw Incomplete(sentence: "This file has no audio that macOS can read")
            }
            (plan.audio, plan.audioFacts, plan.audioEnd) = (NewRender.whole(audio), audioFacts, audioEnd)
        }
        return plan
    }

    /// The same export as a command, one option on each line.
    func typed() -> String? {
        guard let plan = try? plan() else { return nil }
        func word(_ text: String) -> String { CommandLineText.quoted([text]) }
        func path(_ text: String) -> String {
            let short = Wording.path(text)
            // Quotation marks would keep the shell from filling in the home folder.
            return short.hasPrefix("~/") && word(String(short.dropFirst(2))) == String(short.dropFirst(2))
                ? short : word(text)
        }
        var lines = [
            "bullpen export \(path(plan.folder))",
            (frames.allSatisfy(\.isWhitespace) ? "" : "--frames \(frames.filter { !$0.isWhitespace }) ")
                + "--fps \(fps.filter { !$0.isWhitespace }.replacing(",", with: "."))",
        ]
        if !plan.missing.isEmpty, repeatsMissing { lines.append("--missing repeat") }
        if let audio = plan.audio {
            lines.append("--audio \(path(audio))")
            if plan.audioExcess != nil {
                lines.append(audioEnd == .trim ? "--trim-audio" : "--hold-last-frame")
            }
        }
        lines.append("--format \(plan.choices.map(\.typed).joined(separator: ","))")
        lines.append("--to \(path(plan.target))")
        if plan.name != (plan.folder as NSString).lastPathComponent {
            lines.append("--name \(word(plan.name))")
        }
        if (sequences?.count ?? 0) > 1 { lines.append("--sequence \(word(plan.sequence.name))") }
        if replaces { lines.append("--replace") }
        return lines.joined(separator: " \\\n  ")
    }

    // MARK: Doing it

    var isRunning: Bool { done != nil }

    func start() {
        guard !isRunning else { return }
        (problem, made, repeated, done) = (nil, [], [], 0)
        Self.keep(audio, for: folder)
        task = Task {
            do {
                // More frames may be there by now.
                await lookAtFrames()
                let plan = try self.plan()
                let export = try plan.export()
                try Task.checkCancellation()
                repeated = plan.missing
                made = try await export.run { [weak self] number in
                    Task { @MainActor in if let done = self?.done { self?.done = max(done, number) } }
                }
            } catch is CancellationError {
            } catch { problem = Self.words(error) }
            done = nil
        }
    }
    func cancel() { task?.cancel() }
    /// Until it has ended and cleaned up after itself.
    func wait() async { await task?.value }

    static func words(_ error: any Error) -> String {
        (error as? Incomplete)?.sentence ?? (error as? VideoExport.Failure)?.description
            ?? error.localizedDescription
    }
}

/// Plays the finished frames with sound, at the speed of their scene if that is known.
///
/// Large frames can't be read fast enough. So it makes a small video of them first, which goes away afterwards.
@MainActor @Observable
final class Playback {
    let player = AVPlayer()
    /// How many frames are ready, while it prepares.
    private(set) var prepared: Int?
    private(set) var count = 0
    private(set) var isPlaying = false
    /// The place in the video, in frames.
    private(set) var place = 0
    private(set) var problem: String?
    private var rate = FrameRate(24)!
    private var first = 1
    private var file: URL?
    private var version: String?
    private var task: Task<Void, Never>?
    @ObservationIgnored private var watch: Any?
    @ObservationIgnored private var end: (any NSObjectProtocol)?
    /// The frames that are there, by number.
    private var frames: [Int] = []

    /// The number of the frame on screen.
    var frame: Int { first + place }
    /// The one whose picture that is: for a missing frame, the one before stands in.
    var shown: Int { frames.last { $0 <= frame } ?? frame }
    var perSecond: Double { rate.perSecond }
    func has(_ frame: Int) -> Bool { frames.contains(frame) }
    var isReady: Bool { file != nil && prepared == nil }
    var isOpen: Bool { file != nil || prepared != nil }

    /// - Parameters:
    ///   - version: Of the list of frames. The same one plays again without waiting.
    ///   - start: The frame to begin with.
    func play(
        _ frames: [FramesAsk.Frame], fps: Double, look: String?, audio: String, version: String,
        from start: Int?
    ) {
        let version = "\(version) \(fps) \(audio)"
        if self.version == version, isReady {
            begin()
            return
        }
        close()
        let files = Dictionary(frames.compactMap { one in one.file.map { (one.frame, $0) } }) { $1 }
        guard let low = files.keys.min(), let high = files.keys.max(), let rate = FrameRate(fps) else {
            problem = "There are no frames to play"
            return
        }
        let places = VideoExport.places(low...high, in: files).files
        (self.rate, first, count, self.version) = (rate, low, places.count, version)
        (prepared, problem, self.frames) = (0, nil, files.keys.sorted())
        let target = URL.temporaryDirectory.appending(path: "bullpen-playback-\(UUID().uuidString).mp4")
        task = Task {
            do {
                let known = await Task.detached { places.lazy.compactMap { PictureFile.size($0) }.first }
                    .value
                guard let size = known else {
                    throw VideoExport.Failure("None of these frames can be opened")
                }
                let sound = audio.allSatisfy(\.isWhitespace) ? nil : NewRender.whole(audio)
                let isLarge = max(size.width, size.height) > 1280
                var export = VideoExport(
                    frames: places, rate: rate,
                    outputs: [
                        .init(
                            format: .h264, size: VideoSize(isLarge ? .small : .original, frames: size),
                            file: target)
                    ], audio: sound, look: look)
                // A damaged frame is no reason to see nothing of the others.
                export.checksFrames = false
                _ = try await export.run { [weak self] number in
                    Task { @MainActor in
                        guard let self, self.version == version, let now = self.prepared else { return }
                        self.prepared = max(now, number)
                    }
                }
                try Task.checkCancellation()
                file = target
                let item = AVPlayerItem(url: target)
                player.replaceCurrentItem(with: item)
                player.actionAtItemEnd = .pause
                observe(item)
                if let start { await go(to: start - first) }
                try Task.checkCancellation()
                prepared = nil
                begin()
            } catch {
                try? FileManager.default.removeItem(at: target)
                // Somebody has closed it, and may have started another one by now.
                guard !Task.isCancelled else { return }
                (prepared, self.version, file) = (nil, nil, nil)
                problem = VideoExporting.words(error)
            }
        }
    }

    private func observe(_ item: AVPlayerItem) {
        end = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                (self.isPlaying, self.place) = (false, self.count - 1)
            }
        }
        let step = CMTime(value: Int64(rate.seconds), timescale: Int32(rate.frames))
        watch = player.addPeriodicTimeObserver(forInterval: step, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                // It also comes once more after a pause, with the time from before.
                guard let self, self.isPlaying else { return }
                self.place = self.place(at: time)
            }
        }
    }

    private func begin() {
        // From the end it starts over.
        if place >= count - 1 {
            place = 0
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.play()
        isPlaying = true
    }
    func pause() {
        player.pause()
        if isPlaying { place = place(at: player.currentTime()) }
        isPlaying = false
    }
    private func place(at time: CMTime) -> Int {
        min(count - 1, max(0, Int((time.seconds * rate.perSecond + 0.01).rounded(.down))))
    }
    /// Goes there without waiting until the picture has come.
    func show(_ frame: Int) {
        place = min(count - 1, max(0, frame - first))
        let time = CMTime(value: Int64(place * rate.seconds), timescale: Int32(rate.frames))
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func go(toFrame frame: Int) async { await go(to: frame - first) }
    func go(to place: Int) async {
        let place = min(count - 1, max(0, place))
        self.place = place
        let time = CMTime(value: Int64(place * rate.seconds), timescale: Int32(rate.frames))
        await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func close() {
        task?.cancel()
        pause()
        if let watch { player.removeTimeObserver(watch) }
        if let end { NotificationCenter.default.removeObserver(end) }
        (watch, end) = (nil, nil)
        player.replaceCurrentItem(with: nil)
        if let file { try? FileManager.default.removeItem(at: file) }
        (file, version, prepared, place, problem) = (nil, nil, nil, 0, nil)
    }
    /// For tests.
    func wait() async { await task?.value }
}
