import BullpenCore
import Foundation

/// What a render program says about the job once it has loaded the scene. Everything it doesn't say stays out.
public struct SceneFacts: Hashable, Sendable, Codable {
    public var program: String?
    public var engine: String?
    public var frames: FrameSet?
    public var width: Int?
    public var height: Int?
    /// Whether every image file has this size. A scene can also save cropped or scaled ones.
    public var isSizeOfEveryFile = false
    public var format: String?
    public var fps: Double?
    public var samples: Int?
    public var bitDepth: Int?
    /// Such as "GPU".
    public var device: String?
    public var noiseThreshold: Double?
    public var denoiser: String?
    /// How long the shutter is open, as a part of a frame. Missing without motion blur.
    public var shutter: Double?
    public var color: String?
    /// For files that hold light and no view: a picture that says how the program shows that light, and what the view is
    /// called.
    public var look: String?
    public var lookName: String?
    /// Where the scene would save its frames.
    public var folder: String?
    /// Folders outside of that one in which it saves more files with every frame, such as passes.
    public var otherFolders: [String]?
    /// What has a simulation that is worked out while the frames render.
    public var unbaked: [String]?
    /// The scene asks for a GPU, and the program isn't set up for one.
    public var lacksGPU: Bool?
    /// The scene and the files it links to.
    public var files: [String]

    public init(files: [String] = []) { self.files = files }

    /// What the owner should know before many frames are rendered.
    public var warnings: [String] {
        func list(_ some: [String]) -> String {
            let shown = some.prefix(3).joined(separator: ", ")
            return some.count > 3 ? "\(shown) and \(some.count - 3) more" : shown
        }
        var warnings: [String] = []
        if let otherFolders, !otherFolders.isEmpty {
            warnings.append(
                "This scene also has File Output nodes that save to \(list(otherFolders)). Bullpen doesn't check those files, and they'll replace any older ones with the same names"
            )
        }
        if let unbaked, !unbaked.isEmpty {
            warnings.append(
                "This scene has a simulation that isn't baked: \(list(unbaked)). It can look different when Bullpen renders frames on their own, such as test frames, so it's best to bake it in Blender first"
            )
        }
        if lacksGPU == true {
            warnings.append(
                "This scene is set to use the GPU, but Blender isn't set up for it, so it renders on the CPU instead. To change that, choose Metal in Blender under Settings > System"
            )
        }
        return warnings
    }
}

/// Why a frame didn't come out.
public enum FrameFailure: Error, Hashable, Sendable {
    /// The program is still there and can render the next frame.
    case failed(String)
    /// The program is gone, and has to start again.
    case ended(ChildProcess.Ending)
    /// The program can't do this job at all, so trying again is no use.
    case impossible(String)
    /// Someone interrupted it.
    case interrupted

    public var sentence: String {
        switch self {
        case .failed(let message), .impossible(let message): message
        case .interrupted: "It was stopped"
        case .ended(.exited(let code)): "The render program quit with code \(code)"
        case .ended(.signaled(let signal)): "The render program crashed with signal \(signal)"
        }
    }
}

/// Renders one frame at a time with a program that is open.
///
/// One task uses it from beginning to end. Only `interrupt` may come from anywhere, at any moment.
public protocol FrameWorker: Sendable {
    /// `nil` while no program is open.
    var program: ChildProcess? { get async }
    /// Starts the program and waits until the scene is loaded.
    ///
    /// - Parameter willRun: Called for this program and every later one, before it runs.
    func open(willRun: @escaping ChildProcess.WillRun) async throws -> SceneFacts
    /// Renders one frame into an empty folder, and returns once all of its files are there.
    func render(
        _ frame: Int, into folder: String, progress: @escaping @Sendable (_ done: Int, _ total: Int) -> Void
    ) async throws
    /// Lets the program quit. It is gone when this returns.
    func close() async
    /// Ends the program right away, for good: `open` and `render` throw from now on. The frame it is on is lost.
    func interrupt() async
}
