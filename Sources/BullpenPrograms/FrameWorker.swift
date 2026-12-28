import BullpenCore
import Foundation

/// What a render program says about the job once it has loaded the scene. Everything it doesn't say stays out.
public struct SceneFacts: Hashable, Sendable, Codable {
    public var program: String?
    public var engine: String?
    public var frames: FrameSet?
    public var width: Int?
    public var height: Int?
    public var format: String?
    public var fps: Double?
    public var samples: Int?
    /// Where the scene would save its frames.
    public var folder: String?
    /// The scene and the files it links to.
    public var files: [String]

    public init(files: [String] = []) { self.files = files }
}

/// Why a frame didn't come out.
public enum FrameFailure: Error, Hashable, Sendable {
    /// The program is still there and can render the next frame.
    case failed(String)
    /// The program is gone, and has to start again.
    case ended(ChildProcess.Ending)
    /// The program can't do this job at all, so trying again is no use.
    case impossible(String)

    public var sentence: String {
        switch self {
        case .failed(let message), .impossible(let message): message
        case .ended(.exited(let code)): "The render program quit with code \(code)"
        case .ended(.signaled(let signal)): "The render program crashed with signal \(signal)"
        }
    }
}

/// Renders one frame at a time with a program that is open.
public protocol FrameWorker: Sendable {
    /// The process group, for measuring and stopping. `nil` while no program is open.
    var program: ChildProcess? { get async }
    /// Starts the program and waits until the scene is loaded.
    func open() async throws -> SceneFacts
    /// Renders one frame into an empty folder, and returns the names of the files it saved there.
    func render(
        _ frame: Int, into folder: String, progress: @escaping @Sendable (_ done: Int, _ total: Int) -> Void
    ) async throws -> [String]
    /// Lets the program quit after what it is doing.
    func close() async
    /// Ends the program right away. The frame it is on is lost.
    func abort() async
}
