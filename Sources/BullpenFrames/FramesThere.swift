import BullpenCore
import Foundation

/// Pictures in an output folder that have the frame numbers of a job, before the job has rendered anything.
public struct FramesThere: Hashable, Sendable, Codable {
    public var count: Int
    /// The first of them.
    public var example: String

    public init(count: Int, example: String) { (self.count, self.example) = (count, example) }

    /// `nil` if there are none, or no such folder.
    public static func of(_ frames: FrameSet, in folder: URL) -> FramesThere? {
        let found = (FrameSequence.all(in: folder.path(percentEncoded: false)) ?? []).flatMap { sequence in
            sequence.files.filter { frames.contains($0.key) }
        }
        guard let first = found.min(by: { ($0.key, $0.value) < ($1.key, $1.value) }) else { return nil }
        return FramesThere(count: found.count, example: first.value)
    }

    public var sentence: String {
        count == 1
            ? "\(example) is in the output folder already. It stays, and Bullpen asks before it replaces it"
            : "The output folder has \(Words.count(count, "file")) with frame numbers of this job already, such as \(example). They stay, and Bullpen asks before it replaces any of them"
    }
}
