import BullpenCore
import BullpenFrames
import BullpenPictures
import Foundation

/// What somebody wants to export, before it is certain that it can be done.
public struct ExportPlan: Hashable, Sendable {
    public enum AudioEnd: String, Hashable, Sendable, CaseIterable {
        /// The audio stops with the last frame.
        case trim
        /// The last frame stays until the audio is over.
        case hold
    }
    public struct Choice: Hashable, Sendable {
        public var format: VideoFormat
        public var size: VideoSize.Name
        public init(_ format: VideoFormat, _ size: VideoSize.Name) {
            (self.format, self.size) = (format, size)
        }

        /// As it is typed, such as `h264:1080p`. The size can be left out.
        public init?(typed: String) {
            let parts = typed.lowercased().split(separator: ":", omittingEmptySubsequences: false).map(
                String.init)
            guard let format = VideoFormat(rawValue: parts[0]), parts.count <= 2 else { return nil }
            guard parts.count == 2 else {
                self.init(format, .original)
                return
            }
            guard let size = VideoSize.Name(rawValue: parts[1]) else { return nil }
            self.init(format, size)
        }
        public var typed: String {
            size == .original ? format.rawValue : "\(format.rawValue):\(size.rawValue)"
        }
    }

    /// The folder with the frames.
    public var folder: String
    public var sequence: FrameSequence
    /// The frames of the video, in their order.
    public var wanted: [Int]
    public var rate: FrameRate
    /// Whether the frame before stands in for one that is missing.
    public var repeatsMissing = false
    public var audio: String?
    public var audioFacts: AudioFacts?
    /// Only matters if the audio is longer than the frames.
    public var audioEnd: AudioEnd?
    public var choices: [Choice]
    public var target: String
    public var name: String
    public var look: String?
    public var replaces = false

    public init(
        folder: String, sequence: FrameSequence, wanted: [Int], rate: FrameRate, choices: [Choice],
        target: String,
        name: String
    ) {
        (self.folder, self.sequence, self.wanted, self.rate) = (folder, sequence, wanted, rate)
        (self.choices, self.target, self.name) = (choices, target, name)
    }

    /// Which frame is held for which missing ones, if repeats fill the gaps.
    public var repeats: [(frame: Int, for: FrameSet)] {
        guard let first = wanted.first(where: { sequence.files[$0] != nil }) else { return [] }
        var (last, gaps) = (first, [(frame: Int, for: [Int])]())
        for frame in wanted {
            if sequence.files[frame] != nil {
                last = frame
            } else if gaps.last?.frame == last {
                gaps[gaps.count - 1].for.append(frame)
            } else {
                gaps.append((last, [frame]))
            }
        }
        return gaps.map { ($0.frame, FrameSet($0.for)) }
    }
    public var missing: [Int] { wanted.filter { sequence.files[$0] == nil } }
    /// Without the time that the last frame is held.
    public var framesSeconds: Double { Double(wanted.count) / rate.perSecond }
    /// How much longer the audio is. `nil` if it isn't, by as much as one frame.
    public var audioExcess: Double? {
        guard let facts = audioFacts, facts.seconds - framesSeconds > 1 / rate.perSecond else { return nil }
        return facts.seconds - framesSeconds
    }
    private var held: Int {
        guard audioEnd == .hold, audioExcess != nil, let facts = audioFacts else { return 0 }
        return max(0, Int((facts.seconds * rate.perSecond).rounded(.up)) - wanted.count)
    }
    public var seconds: Double { Double(wanted.count + held) / rate.perSecond }

    public func file(_ choice: Choice) -> URL {
        let size = choice.size == .original ? "" : "-\(choice.size.rawValue)"
        return URL(filePath: target, directoryHint: .isDirectory)
            .appending(path: "\(name)-\(choice.format.rawValue)\(size).\(choice.format.fileExtension)")
    }
    public func estimatedBytes(_ choice: Choice, frames size: (width: Int, height: Int)) -> Int64 {
        choice.format.estimatedBytes(
            VideoSize(choice.size, frames: size), seconds: seconds, rate, hasAudio: audio != nil)
    }

    /// The size of the frames, from the first one that is there.
    public func frameSize() -> (width: Int, height: Int)? {
        wanted.lazy.compactMap { sequence.files[$0] }.first.flatMap {
            PictureFile.size((folder as NSString).appendingPathComponent($0))
        }
    }

    /// Says in a sentence what is still missing or wrong.
    public func export() throws -> VideoExport {
        typealias Failure = VideoExport.Failure
        guard !choices.isEmpty else { throw Failure("Choose at least one format") }
        guard !name.allSatisfy(\.isWhitespace), !name.contains("/") else {
            throw Failure("The videos need a name")
        }
        let (places, missing) = VideoExport.places(wanted, in: sequence.files)
        guard !places.isEmpty else {
            throw Failure("None of these frames is in \((folder as NSString).lastPathComponent)")
        }
        guard missing.isEmpty || repeatsMissing else {
            let words =
                missing.count == 1 ? "Frame \(missing[0]) is missing" : "\(missing.count) frames are missing"
            let isOne = missing.count == 1
            throw Failure(
                "\(words). Render \(isOne ? "it" : "them") first, or fill the \(isOne ? "gap" : "gaps") with repeated frames"
            )
        }
        guard audioExcess == nil || audioEnd != nil else {
            throw Failure(
                "The audio is longer than the video. Trim the audio or hold the last frame")
        }
        guard let size = frameSize() else { throw Failure("\(places[0]) can't be opened") }
        var frames = places.map { (folder as NSString).appendingPathComponent($0) }
        frames += Array(repeating: frames.last!, count: held)
        var export = VideoExport(
            frames: frames, rate: rate,
            outputs: choices.map {
                .init(format: $0.format, size: VideoSize($0.size, frames: size), file: file($0))
            },
            audio: audio, look: look)
        export.replaces = replaces
        return export
    }
}
