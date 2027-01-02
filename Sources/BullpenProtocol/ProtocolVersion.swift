/// Which Bullpen this is.
public enum Bullpen {
    public static let version = "1.0.1"
}

/// The version of the messages between the service and its clients.
///
/// A new `minor` adds things an older client can ignore. A new `major` means they can't talk.
public struct ProtocolVersion: Codable, Hashable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    public static let current = ProtocolVersion(major: 1, minor: 2)

    public func canTalk(to other: ProtocolVersion) -> Bool { major == other.major }
    /// Whether something that was added in the other version is part of this one.
    public func includes(_ other: ProtocolVersion) -> Bool { major == other.major && minor >= other.minor }

    public var description: String { "\(major).\(minor)" }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let parts = try container.decode(String.self).split(separator: ".", omittingEmptySubsequences: false)
            .map { part in part.allSatisfy { "0"..."9" ~= $0 } ? Int(part) : nil }
        guard parts.count == 2, let major = parts[0], let minor = parts[1] else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a version")
        }
        self.init(major: major, minor: minor)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
