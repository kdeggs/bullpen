import BullpenCore

/// A Blender command the way a person types it, such as `blender -b shot.blend -a`.
///
/// Bullpen runs the same command with its driver in the place of `-a` or `-f`, so everything else keeps its meaning.
/// Blender reads its options in order.
public struct BlenderCommand: Hashable, Sendable {
    public enum Problem: Error, Hashable, Sendable {
        /// Nothing in the command renders. A script of its own may, and Bullpen can't split that into frames.
        case noFramesAsked
        /// `-f +1` and `-f -1` depend on the scene's frame range, which only Blender knows.
        case relativeFrame(String)
        case missingValue(String)
        case badFrames(String)

        public var sentence: String {
            switch self {
            case .noFramesAsked:
                "This Blender command doesn't render frames by itself. Add -a or -f, or give the command for one frame"
            case .relativeFrame(let text):
                "Bullpen can't tell which frame -f \(text) means. Use the frame's number"
            case .missingValue(let option): "\(option) needs a value"
            case .badFrames(let text): "\"\(text)\" isn't a list of frames"
            }
        }
    }

    public let executable: String
    /// The frames asked for with `-f`. With `-a`, the scene decides.
    public let frames: FrameSet?

    /// Whether the command says where its frames go. Blender reads that only before it starts to render.
    public let namesOutput: Bool

    private let before: [String]
    private let after: [String]

    /// Whether this looks like Blender at all, going by the name of the program.
    public static func isBlender(_ command: [String]) -> Bool {
        guard let name = command.first?.split(separator: "/").last?.lowercased() else { return false }
        return name == "blender" || name.hasPrefix("blender-")
    }

    public init(_ command: [String]) throws(Problem) {
        executable = command.first ?? "blender"
        var frames: FrameSet?
        var place: Int?
        var kept: [String] = []
        var isBackground = false
        var namesOutput = false
        var rest = command.dropFirst()
        while let option = rest.popFirst() {
            switch option {
            case "--":
                // Everything after this belongs to a script.
                kept.append(option)
                kept += rest
                rest = []
            case "-a", "--render-anim":
                place = place ?? kept.count
            case "-f", "--render-frame":
                guard let text = rest.popFirst() else { throw .missingValue(option) }
                frames = try Self.frames(text, addedTo: frames)
                place = place ?? kept.count
            case "-b", "--background":
                isBackground = true
                kept.append(option)
            case _ where Self.takesValue.contains(option):
                guard let value = rest.popFirst() else { throw .missingValue(option) }
                kept += [option, value]
                if place == nil, ["-o", "--render-output"].contains(option) { namesOutput = true }
            default:
                kept.append(option)
            }
        }
        guard let place else { throw .noFramesAsked }
        self.frames = frames
        self.namesOutput = namesOutput
        before = (isBackground ? [] : ["-b"]) + kept[..<place]
        after = Array(kept[place...])
    }

    /// The command with the driver in it.
    public func driven(by driver: String) -> [String] {
        [executable] + before + ["-P", driver] + after
    }

    /// Blender renders every `-f` in the command.
    private static func frames(_ text: String, addedTo earlier: FrameSet?) throws(Problem) -> FrameSet {
        if text.hasPrefix("+") || text.hasPrefix("-") { throw .relativeFrame(text) }
        // Blender writes a range as 1..10.
        guard let frames = try? FrameSet(parsing: text.replacing("..", with: "-")) else {
            throw .badFrames(text)
        }
        return earlier?.union(frames) ?? frames
    }

    /// Options whose next word is a value, so that a value such as `-a` isn't taken for an option.
    private static let takesValue: Set<String> = [
        "-s", "--frame-start", "-e", "--frame-end", "-j", "--frame-jump", "-o", "--render-output", "-E",
        "--engine",
        "-t", "--threads", "-F", "--render-format", "-x", "--use-extension", "-S", "--scene", "-P",
        "--python",
        "--python-text", "--python-expr", "--python-exit-code", "--addons", "--log", "--log-level",
        "--log-file",
        "--gpu-backend", "--gpu-vsync", "--debug-value", "--app-template", "--verbose", "--cycles-device",
        "--command", "-c",
    ]
}
