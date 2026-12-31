import Darwin

/// Why a frame file can't be used.
public struct FrameProblem: Error, Hashable, Sendable, CustomStringConvertible {
    public enum Kind: Hashable, Sendable {
        case missing
        /// It exists, but macOS couldn't read it. The text says why.
        case unreadable(String)
        /// The file ends before the image does.
        case cutShort
        /// All the bytes may be there, but they aren't a whole image. The text says what is wrong, for the log.
        case damaged(String)
        /// Something wrote to the file while it was being read.
        case changing
        case wrongSize(found: PixelSize, expected: PixelSize)
    }

    /// The name of the file, without its folder.
    public var file: String
    public var kind: Kind

    public init(file: String, kind: Kind) {
        self.file = file
        self.kind = kind
    }

    /// The same without the name of the file, for a list of frames.
    public var short: String {
        switch kind {
        case .missing: "Missing"
        case .unreadable(let reason): "Can't be read: \(reason)"
        case .cutShort: "Incomplete"
        case .damaged(let detail): detail.prefix(1).uppercased() + detail.dropFirst()
        case .changing: "Still being written"
        case .wrongSize(let found, let expected): "\(found) instead of \(expected)"
        }
    }

    public var description: String {
        switch kind {
        case .missing: "\(file) is missing"
        case .unreadable(let reason): "\(file) can't be read: \(reason)"
        case .cutShort: "\(file) is incomplete"
        case .damaged(let detail): "\(file) is damaged: \(detail)"
        case .changing: "\(file) is still being written"
        case .wrongSize(let found, let expected): "\(file) is \(found), expected \(expected)"
        }
    }
}

/// Width and height in pixels.
public struct PixelSize: Hashable, Sendable, Codable, CustomStringConvertible {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var description: String { "\(width) × \(height)" }
}

/// What a check found, before the name of the file is known.
enum Damage: Error, Hashable {
    case cutShort
    case broken(String)
    case changing
    case system(Int32)
}

extension FrameProblem {
    init(file: String, damage: Damage) {
        let kind: Kind =
            switch damage {
            case .cutShort: .cutShort
            case .broken(let detail): .damaged(detail)
            case .changing: .changing
            case .system(ENOENT), .system(ENOTDIR): .missing
            case .system(let code): .unreadable(systemReason(code))
            }
        self.init(file: file, kind: kind)
    }
}
