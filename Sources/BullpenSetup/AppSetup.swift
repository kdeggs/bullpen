import BullpenProtocol
import Foundation

/// What the Mac app can set up by itself. A downloaded copy has the service and the command in it, so nobody needs
/// Terminal for them. One that was built from source comes with a command that installs the service.
public struct AppSetup: Sendable {
    private let home: BullpenHome
    private let agent: ServiceAgent
    private let release: InstalledRelease?
    public let command: CommandLink?

    /// - Parameters:
    ///   - program: The command inside the app.
    ///   - agents: Where macOS looks for background services.
    ///   - hasCommand: Whether it can add the command. `nil` to find out.
    public init(
        home: BullpenHome, program: String = Self.ownCommand, user: URL = .homeDirectory,
        agents: URL = .libraryDirectory.appending(path: "LaunchAgents"), hasCommand: Bool? = nil
    ) {
        self.home = home
        agent = ServiceAgent(home: home, agents: agents)
        release =
            FileManager.default.isExecutableFile(atPath: program) ? InstalledRelease(with: program) : nil
        // The command always speaks to the usual service, so a second one has no command of its own.
        command = hasCommand ?? home.isUsual ? release.map { CommandLink(to: $0, user: user) } : nil
    }
    public static var ownCommand: String {
        Bundle.main.bundleURL.appending(path: "Contents/Helpers/bullpen").path(percentEncoded: false)
    }

    public var hasPrograms: Bool { release != nil }
    public var isInstalled: Bool { agent.isInstalled }
    /// Why this copy can't install the service yet.
    public var obstacle: String? {
        guard release?.isInTemporaryPlace == true else { return nil }
        return
            "Move Bullpen to your Applications folder and open it from there. macOS is running this download from a temporary location, where the service can't be installed."
    }

    /// Installs the service, or starts the one that is installed. Goes on to the end once it has begun.
    public func start() async throws {
        guard isInstalled else { return try await install() }
        let claim = try agent.claimToInstall()
        try await Self.toTheEnd {
            defer { withExtendedLifetime(claim) {} }
            try await agent.restart()
        }
    }
    /// Stopping halfway would leave the queue without a service.
    private static func toTheEnd(_ work: @escaping @Sendable () async throws -> Void) async throws {
        try await Task { try await work() }.value
    }

    /// Gives a service that was installed from another place, or that has another version, the one of this app. Waits until
    /// that cuts nothing off.
    ///
    /// - Parameter change: Hears the names of the jobs that still have to end.
    public func connect(_ change: @Sendable ([String]) -> Void) async throws {
        try check()
        let claim = try agent.claimToInstall()
        let room = Room(home: home)
        do {
            if agent.isLoaded { try await room.wait { change($0.map(Reading.waits)) } }
            try Task.checkCancellation()
        } catch {
            // The queue goes on right away.
            await room.leave()
            throw error
        }
        change([])
        try await install(under: claim)
        // The link of the command may still lead to where the app was before.
        if let command, command.state == .otherCopy { try? command.turnOn() }
    }

    private func check() throws {
        if let obstacle { throw ServiceAgent.Failure(description: obstacle) }
    }
    private func install(under claim: ServiceAgent.Claim? = nil) async throws {
        try check()
        guard let release else {
            throw ServiceAgent.Failure(description: "The service program isn't in this copy of Bullpen")
        }
        try await Self.toTheEnd {
            try await agent.install(program: release.service.path(percentEncoded: false), under: claim)
        }
    }
}
