import BullpenProtocol
import CryptoKit
import Foundation

/// The background service as macOS knows it: a launch agent in the owner's own account. No administrator is needed.
public struct ServiceAgent: Sendable {
    public struct Failure: Error, Hashable, Sendable, CustomStringConvertible {
        public var description: String
        public init(description: String) { self.description = description }
    }

    /// Must never change, or macOS asks everyone for access to their folders again.
    public static let usualLabel = "dev.bullpen.service"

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
    func properties(program: String) -> [String: Any] {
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
        if !home.isUsual { properties["EnvironmentVariables"] = ["BULLPEN_HOME": home.path] }
        return properties
    }

    /// Installs the service, or the new version of it, and waits until it answers.
    ///
    /// - Parameter program: `bullpend`, in a place where it stays.
    public func install(program: String) async throws {
        guard FileManager.default.isExecutableFile(atPath: program) else {
            throw Failure(description: "The service program isn't at \(program)")
        }
        let files = FileManager.default
        try files.createDirectory(at: agents, withIntermediateDirectories: true)
        try files.createDirectory(
            at: home.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try PropertyListSerialization.data(
            fromPropertyList: properties(program: program), format: .xml, options: 0)
        try checkAccess()
        try await unload()
        try data.write(to: file, options: .atomic)
        let result = Self.launchctl("bootstrap", Self.domain, file.path(percentEncoded: false))
        guard result.code == 0 else {
            throw Failure(description: "macOS didn't start the service: \(result.output)")
        }
        try await waitUntilReady()
    }

    /// Found out first, so that a service never ends for nothing.
    private func checkAccess() throws {
        let path = agents.path(percentEncoded: false)
        guard access(path, F_OK) != 0 || access(path, W_OK) == 0 else {
            throw Failure(description: "This program isn't allowed to change \(path)")
        }
    }

    /// Ends the service and takes it off this Mac. The queue, its history and all frames stay.
    public func remove() async throws {
        try checkAccess()
        try await unload()
        do { if isInstalled { try FileManager.default.removeItem(at: file) } } catch {
            throw Failure(description: "The service couldn't be removed: \(error.localizedDescription)")
        }
    }

    /// Lets only one program at a time install or remove, until it ends. Nil if another one is at it.
    public func claim() -> Claim? { Claim(agents.path(percentEncoded: false)) }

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

    /// Ends the service and starts it again. Renders finish their frame and go on.
    public func restart() async throws {
        guard isInstalled else { throw Failure(description: "The service isn't installed") }
        try await unload()
        let result = Self.launchctl("bootstrap", Self.domain, file.path(percentEncoded: false))
        guard result.code == 0 else {
            throw Failure(description: "macOS didn't start the service: \(result.output)")
        }
        try await waitUntilReady()
    }

    /// The program that is installed now.
    public var program: String? { (Self.read(file)?["ProgramArguments"] as? [String])?.first }

    /// Other Bullpens in this account, each with a folder of its own.
    public var others: [(home: String, program: String)] {
        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: agents.path(percentEncoded: false))) ?? []
        return names.sorted().compactMap { name in
            guard name.hasPrefix("\(Self.usualLabel)."), name.hasSuffix(".plist"),
                name != file.lastPathComponent,
                let properties = Self.read(agents.appending(path: name)),
                let program = (properties["ProgramArguments"] as? [String])?.first,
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

    private func waitUntilReady() async throws {
        for _ in 0..<100 {
            if let client = try? Client(path: home.socket), (try? await client.ask(AboutAsk())) != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(
            description: "The service was started and doesn't answer. Its messages are in \(home.serviceLog)")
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
