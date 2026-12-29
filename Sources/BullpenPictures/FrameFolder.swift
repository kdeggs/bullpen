import Foundation

/// The image sequences in a folder. Pictures belong together if only the number at the end of their names differs.
public struct FrameSequence: Hashable, Sendable {
    /// Such as `shot_####.png`.
    public var name: String
    /// By frame number.
    public var files: [Int: String]
    public var frames: [Int] { files.keys.sorted() }

    /// The largest frame number that a render program accepts. A longer number is a date or a name.
    static let mostFrame = 1_048_574

    /// The one with the most frames first. `nil` if the folder can't be opened.
    public static func all(in folder: String) -> [FrameSequence]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        var found: [String: [Int: String]] = [:]
        for name in names where !name.hasPrefix(".") {
            guard
                let match = name.firstMatch(
                    of: /(\d+)\.(?:png|jpe?g|tiff?|exr|webp|bmp|tga|dpx|hdr|cin|jp2)$/.ignoresCase()),
                let frame = Int(match.1), frame <= mostFrame
            else { continue }
            let pattern = name.replacingCharacters(in: match.1.startIndex..<match.1.endIndex, with: "####")
            found[pattern, default: [:]][frame] = name
        }
        return found.map { FrameSequence(name: $0.key, files: $0.value) }
            .sorted { ($1.files.count, $0.name) < ($0.files.count, $1.name) }
    }
}
