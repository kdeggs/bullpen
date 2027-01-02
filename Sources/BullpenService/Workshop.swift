import BullpenPrograms
import BullpenProtocol
import Foundation

/// Gets jobs ready to run: which program, with which files around it.
public struct Workshop: Sendable {
    private let home: BullpenHome
    private let store: Store
    private let driver: String
    let plugins: PluginStore
    /// What every program gets from the service's own surroundings. None of it is saved with a job.
    private let surroundings: [String: String]

    public init(home: BullpenHome, store: Store, environment: [String: String]) throws {
        self.home = home
        self.store = store
        plugins = PluginStore(folder: home.plugins)
        surroundings = environment.filter {
            ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL"].contains($0.key)
        }
        let programs = home.folder.appending(path: "programs")
        for folder in [home.logs, programs] {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // Written every time, so it always fits this version.
        let file = programs.appending(path: "blender-driver.py")
        try Data(PackageResources.driver_py).write(to: file, options: .atomic)
        driver = file.path(percentEncoded: false)
    }

    public func log(of job: JobRecord) -> String {
        home.logs.appending(path: "job-\(job.id).log").path(percentEncoded: false)
    }

    /// What it has before it is a job.
    func environment(of request: JobRecord.Request) -> [String: String] {
        surroundings.merging(request.environment) { $1 }
    }
    func environment(of job: JobRecord) -> [String: String] {
        var environment = environment(of: job.request)
        environment["BULLPEN_JOB"] = "\(job.id)"
        if !home.isUsual { environment["BULLPEN_HOME"] = home.path }
        return environment
    }

    public func stage(_ job: JobRecord) throws -> any Performance {
        let environment = environment(of: job)
        let setup = ChildProcess.Setup(
            command: job.request.command, directory: job.request.directory, environment: environment,
            log: log(of: job))
        // Drivers write down there how their scene shows its light.
        let driven = environment.merging(["BULLPEN_LOOKS": home.looks.path(percentEncoded: false)]) { $1 }
        let retries = try Settings(from: store).retries
        var rules = JobRun.Rules()
        rules.retries = retries
        if let command = job.request.frameCommand {
            let worker = CommandWorker(command, frames: job.request.frames, setup: setup)
            return JobRun(job.id, store: store, worker: worker, rules: rules)
        }
        if let command = try? BlenderCommand(job.request.command) {
            let worker = BlenderWorker(
                command, driver: driver, directory: setup.directory, environment: driven, log: setup.log)
            return JobRun(job.id, store: store, worker: worker, rules: rules)
        }
        if let name = job.request.plugin {
            let plugin = try plugins.plugin(named: name)
            var setup = setup
            (setup.command, setup.environment) = (plugin.driven(job.request.command), driven)
            let worker = DriverWorker(setup, name: plugin.name, frames: job.request.frames)
            return JobRun(job.id, store: store, worker: worker, rules: rules)
        }
        return CommandRun(setup, retries: retries)
    }
}
