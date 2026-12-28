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
        try await unload()
        try data.write(to: file, options: .atomic)
        let result = Self.launchctl("bootstrap", Self.domain, file.path(percentEncoded: false))
        guard result.code == 0 else {
            throw Failure(description: "macOS didn't start the service: \(result.output)")
        }
        try await waitUntilReady()
    }

    /// Ends the service and takes it off this Mac. The queue, its history and all frames stay.
    public func remove() async throws {
        try await unload()
        if isInstalled { try FileManager.default.removeItem(at: file) }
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
    public var program: String? {
        guard let data = try? Data(contentsOf: file),
            let properties = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any]
        else { return nil }
        return (properties["ProgramArguments"] as? [String])?.first
    }

    public var isLoaded: Bool { Self.launchctl("print", "\(Self.domain)/\(label)").code == 0 }

    private func unload() async throws {
        guard isLoaded else { return }
        _ = Self.launchctl("bootout", "\(Self.domain)/\(label)")
        // launchd answers before the service has ended.
        for _ in 0..<100 {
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
