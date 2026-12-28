/// What is wrong with a frame file.
public enum FrameProblem: Error, Hashable, Sendable {
    case missing
    case unreadable
    case truncated
    case wrongSize(width: Int, height: Int)
}
