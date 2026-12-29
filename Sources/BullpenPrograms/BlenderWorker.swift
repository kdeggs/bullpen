import Foundation

/// Keeps one Blender open, with the driver in `Programs/blender/driver.py`.
public typealias BlenderWorker = DriverWorker

extension DriverWorker {
    /// - Parameters:
    ///   - driver: The path of the driver script.
    ///   - patience: How long Blender may take to quit after its last frame.
    public init(
        _ command: BlenderCommand, driver: String, directory: String, environment: [String: String],
        log: String, patience: Duration = .seconds(20)
    ) {
        self.init(
            ChildProcess.Setup(
                command: command.driven(by: driver), directory: directory, environment: environment, log: log),
            name: "Blender", frames: command.frames, patience: patience)
    }
}
