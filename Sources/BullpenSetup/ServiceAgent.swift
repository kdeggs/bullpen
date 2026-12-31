import BullpenProtocol
import CryptoKit
import Foundation

/// The background service as macOS knows it: a launch agent in the owner's own account. No administrator is needed.
public struct ServiceAgent: Sendable {
    public struct Failure: Error, Hashable, Sendable, CustomStringConvertible {
        public var description: String
        /// A new version was tried and didn't work, and the one before runs again.
        public var isUndone = false
        public init(description: String) { self.description = description }
    }

    /// Must never change, or macOS asks everyone for access to their folders again.
    public static let usualLabel = "dev.bullpen.service"

    /// launchd knows nothing of it. It says which installed programs belong to this service.
    public static let originKey = "BULLPEN_INSTALLED_FROM"

    public let home: BullpenHome
    public let label: String
    private let agents: URL

    public init(home: BullpenHome, agents: URL = .libraryDirectory.appending(path: "LaunchAgents")) {
        self.home = home
        self.agents = agents
        if home.isUsual {
            label = Self.usualLabel
        } else {
            // Another folder is another service, so both can run at the same time.
            let hash = SHA256.hash(data: Data(home.path.utf8)).prefix(4).map { String(format: "%02x", $0) }
            label = "\(Self.usualLabel).\(hash.joined())"
        }
    }

    public var file: URL { agents.appending(path: "\(label).plist") }
    public var isInstalled: Bool { FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }

    /// What launchd needs to know.
    ///
    /// - Parameter origin: Where the program was copied from.
    func properties(program: String, from origin: String? = nil) -> [String: Any] {
        var properties: [String: Any] = [
            "Label": label,
            "ProgramArguments": [program],
            "RunAtLoad": true,
            // Back after a crash, and not after `remove` or a clean end.
            "KeepAlive": ["SuccessfulExit": false],
            // Anything else slows down every render the service starts. See decision 0005.
            "ProcessType": "Standard",
            // Renders go on when the service ends.
            "AbandonProcessGroup": true,
            "StandardOutPath": home.serviceLog,
            "StandardErrorPath": home.serviceLog,
        ]
        var environment = Rehearsal.variables
        if !home.isUsual { environment["BULLPEN_HOME"] = home.path }
        environment[Self.originKey] = origin
        if !environment.isEmpty { properties["EnvironmentVariables"] = environment }
        return properties
    }

    /// Installs the service, or a new version of it. If the new one doesn't answer, the version before comes back with the
    /// queue as it was.
    ///
    /// Ask with `UpdateAsk` first, so that nothing is cut off. It can be interrupted at any point: the next install sorts
    /// out what it finds.
    ///
    /// - Parameters:
    ///   - program: `bullpend`, in a place where it stays.
    ///   - patience: How long the new version may take to answer.
    ///   - claim: From `claimToInstall`, if the caller has it already.
    public func install(program: String, patience: Duration = .seconds(60), under claim: Claim? = nil)
        async throws
    {
        guard FileManager.default.isExecutableFile(atPath: program) else {
            throw Failure(description: "The service program isn't at \(program)")
        }
        let claim = try claim ?? claimToInstall()
        defer { withExtendedLifetime(claim) {} }
        try FileManager.default.createDirectory(
            at: home.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let versions = Versions(home: home)
        guard versions.hasRoom else {
            throw Failure(
                description:
                    "There isn't enough disk space to keep a copy of the queue, so nothing was installed"
            )
        }
        // Without starting the version before, or a job could begin just to be cut off.
        try await undoUnlessItWorks(versions)
        let wasInstalled = isInstalled
        do { try versions.stage(program) } catch {
            if wasInstalled, !isLoaded { try await start(.seconds(60)) }
            throw error
        }
        try await unload()
        do { try versions.saveQueue(isFirst: !wasInstalled) } catch {
            // Nothing has changed yet.
            if wasInstalled { try await start(.seconds(60)) }
            throw Failure(description: "The queue couldn't be copied, so nothing was installed. \(error)")
        }
        do {
            try versions.swap()
            try await start(from: program, patience)
        } catch {
            try await undo(versions)
            guard wasInstalled, versions.hasProgram else { throw error }
            try await start(.seconds(60))
            var failure = Failure(
                description:
                    "The new version didn't start, so Bullpen went back to the previous one with the same queue. "
                    + "\(error)")
            failure.isUndone = true
            throw failure
        }
        try versions.confirm()
        // The service notices within a moment. From then on jobs start, and nobody hears about an update that is over.
        for _ in 0..<50 where await about()?.isOnTrial == true {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Finishes an install that was interrupted: a version that answers stays, and any other is undone.
    public func settle(under claim: Claim) async throws {
        let versions = Versions(home: home)
        guard versions.isUnsettled else { return }
        try await undoUnlessItWorks(versions)
        if isInstalled, !isLoaded { try await start(.seconds(60)) }
    }

    /// If it is undone, no service runs afterwards.
    private func undoUnlessItWorks(_ versions: Versions) async throws {
        guard versions.isUnsettled else { return }
        if await about()?.isOnTrial == true { return try versions.confirm() }
        try await undo(versions)
    }

    private func undo(_ versions: Versions) async throws {
        try await unload()
        // Before the mark is gone that says it.
        if versions.isFirst { try? FileManager.default.removeItem(at: file) }
        try versions.undo()
        if !versions.hasProgram { try? FileManager.default.removeItem(at: file) }
    }

    /// Lets the service run again that `remove` took off, with the version it had.
    public func putBack(from origin: String?) async throws { try await start(from: origin, .seconds(60)) }

    /// In one step, and without a file of its own in a folder that belongs to everybody.
    private func write(from origin: String?) throws {
        let new = home.unfinishedAgent
        let properties = properties(
            program: Versions(home: home).executable, from: origin ?? (isInstalled ? self.origin : nil))
        let data = try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
        try data.write(to: URL(filePath: new))
        guard rename(new, file.path(percentEncoded: false)) != 0 else { return }
        let reason = errno
        unlink(new)
        // With the queue on another drive, it can't be moved.
        if reason == EXDEV { return try data.write(to: file, options: .atomic) }
        throw Failure(
            description:
                "\(file.path(percentEncoded: false)) can't be written: \(String(cString: strerror(reason)))")
    }

    func start(from origin: String? = nil, _ patience: Duration) async throws {
        try write(from: origin)
        let result = Self.launchctl("bootstrap", Self.domain, file.path(percentEncoded: false))
        guard result.code == 0 else {
            throw Failure(description: "macOS didn't start the service: \(result.output)")
        }
        try await waitUntilReady(patience)
    }

    /// Found out first, so that a service never ends for nothing.
    public func checkAccess() throws {
        let path = agents.path(percentEncoded: false)
        guard access(path, F_OK) != 0 || access(path, W_OK) == 0 else {
            throw Failure(description: "This program isn't allowed to change \(path)")
        }
    }

    /// Ends the service and takes it off this Mac. The queue, its history and all frames stay.
    public func remove() async throws {
        try checkAccess()
        // It answers, so it works. Otherwise the next install would undo what was added to the queue meanwhile.
        let versions = Versions(home: home)
        if versions.isOnTrial, await about()?.isOnTrial == true { try versions.confirm() }
        try await unload()
        do { if isInstalled { try FileManager.default.removeItem(at: file) } } catch {
            throw Failure(description: "The service couldn't be removed: \(error.localizedDescription)")
        }
    }

    /// Lets only one program at a time install or remove, until it ends. Nil if another one is at it.
    public func claim() -> Claim? { Claim(agents.path(percentEncoded: false)) }

    /// The same for an install, which may be the first to need the folder.
    public func claimToInstall() throws -> Claim {
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try checkAccess()
        guard let claim = claim() else {
            throw Failure(description: "Bullpen is already being installed or uninstalled")
        }
        return claim
    }

    /// It locks the folder itself, so it leaves no file behind.
    public final class Claim: Sendable {
        private let folder: Int32
        init?(_ path: String) {
            folder = open(path, O_RDONLY | O_CLOEXEC)
            // Without the folder there is nothing to protect.
            if folder >= 0, flock(folder, LOCK_EX | LOCK_NB) != 0 { return nil }
        }
        deinit { if folder >= 0 { close(folder) } }
    }

    /// Ends the service and starts it again. Renders finish their frame first, and resume afterwards.
    public func restart() async throws {
        guard isInstalled else { throw Failure(description: "The service isn't installed") }
        try await unload()
        let result = Self.launchctl("bootstrap", Self.domain, file.path(percentEncoded: false))
        guard result.code == 0 else {
            throw Failure(description: "macOS didn't start the service: \(result.output)")
        }
        try await waitUntilReady()
    }

    /// Where the service that is installed now was copied from.
    public var origin: String? { Self.read(file).flatMap(Self.origin) }

    private static func origin(_ properties: [String: Any]) -> String? {
        (properties["EnvironmentVariables"] as? [String: String])?[originKey]
            ?? (properties["ProgramArguments"] as? [String])?.first
    }

    /// Other Bullpens in this account, each with a folder of its own.
    public var others: [(home: String, program: String)] {
        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: agents.path(percentEncoded: false))) ?? []
        return names.sorted().compactMap { name in
            guard name.hasPrefix("\(Self.usualLabel)."), name.hasSuffix(".plist"),
                name != file.lastPathComponent,
                let properties = Self.read(agents.appending(path: name)),
                let program = Self.origin(properties),
                let home = (properties["EnvironmentVariables"] as? [String: String])?["BULLPEN_HOME"]
            else { return nil }
            return (home, program)
        }
    }

    private static func read(_ file: URL) -> [String: Any]? {
        (try? Data(contentsOf: file)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
    }

    public var isLoaded: Bool { Self.launchctl("print", "\(Self.domain)/\(label)").code == 0 }

    private func unload() async throws {
        guard isLoaded else { return }
        _ = Self.launchctl("bootout", "\(Self.domain)/\(label)")
        // launchd answers before the service has ended. It gives one that hangs 20 seconds.
        for _ in 0..<300 {
            if !isLoaded { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(description: "The service that was running didn't end")
    }

    private func waitUntilReady(_ patience: Duration = .seconds(10)) async throws {
        let end = ContinuousClock.now + patience
        while ContinuousClock.now < end {
            if await about() != nil { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(
            description: "The service was started and doesn't answer. Its messages are in \(home.serviceLog)")
    }

    /// A service that hangs may accept the question and never answer.
    private func about() async -> AboutAsk.Answer? {
        guard let client = try? Client(path: home.socket) else { return nil }
        let timer = Task {
            try await Task.sleep(for: .seconds(2))
            client.close()
        }
        defer { timer.cancel() }
        return try? await client.ask(AboutAsk())
    }

    private static var domain: String { "gui/\(getuid())" }

    private static func launchctl(_ arguments: String...) -> (code: Int32, output: String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (process.terminationStatus, text)
    }
}
