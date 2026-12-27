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

    public static let current = ProtocolVersion(major: 1, minor: 0)

    public func canTalk(to other: ProtocolVersion) -> Bool { major == other.major }

    public var description: String { "\(major).\(minor)" }
}
