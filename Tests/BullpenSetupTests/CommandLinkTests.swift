import BullpenProtocol
import Foundation
import Testing

@testable import BullpenSetup

@Suite("The command and the service from the app", .timeLimit(.minutes(1)))
struct CommandLinkTests {
    private let user = URL.temporaryDirectory.appending(
        path: "bullpen-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var link: CommandLink { CommandLink(to: release("Applications"), user: user) }
    private func release(_ folder: String) -> InstalledRelease {
        InstalledRelease(app: user.appending(path: "\(folder)/Bullpen.app", directoryHint: .isDirectory))
    }
    private func remove() { try? FileManager.default.removeItem(at: user) }

    @Test("Turning it off leaves everything as it was before")
    func onAndOff() throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        #expect(link.state == .off)
        try link.turnOn()
        #expect(link.state == .on)
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: link.file.path)
                == release("Applications").command.path)
        try link.turnOn()
        try link.turnOff()
        #expect(try FileManager.default.contentsOfDirectory(atPath: user.path).isEmpty)
        // Something else of the owner's keeps the folder.
        let other = user.appending(path: ".local/bin/other")
        try link.turnOn()
        try Data().write(to: other)
        try link.turnOff()
        #expect(link.state == .off && FileManager.default.fileExists(atPath: other.path))
    }

    @Test("What was there before stays: an empty folder, and files with similar names")
    func before() throws {
        defer { remove() }
        let folder = link.file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try link.turnOn()
        try link.turnOff()
        #expect(FileManager.default.fileExists(atPath: folder.path))
        let other = folder.appending(path: "bullpen.new")
        try Data("mine".utf8).write(to: other)
        try link.turnOn()
        #expect(try String(contentsOf: other, encoding: .utf8) == "mine")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == [
                "bullpen", "bullpen.new",
            ])
    }

    @Test("Deleting the app takes its link along, and no other one")
    func deletingTheApp() throws {
        defer { remove() }
        for folder in ["Applications", "Downloads"] {
            let info = release(folder).app.appending(path: "Contents/Info.plist")
            try FileManager.default.createDirectory(
                at: info.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": "dev.bullpen.app"], format: .xml, options: 0
            ).write(to: info)
        }
        try link.turnOn()
        try release("Applications").remove(user: user)
        #expect(link.state == .off && !release("Applications").isThere && release("Downloads").isThere)
    }

    @Test("Another program of that name stays, and a link to another copy is replaced")
    func others() throws {
        defer { remove() }
        try FileManager.default.createDirectory(
            at: link.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: link.file)
        #expect(link.state == .foreign)
        #expect(throws: ServiceAgent.Failure.self) { try link.turnOn() }
        try link.turnOff()
        #expect(try String(contentsOf: link.file, encoding: .utf8) == "mine")
        // Installed from source: the command of the same service.
        let service = user.appending(path: ".local/libexec/bullpen/bullpend")
        try FileManager.default.createDirectory(
            at: service.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: service)
        #expect(link.state == .fromSource)
        try link.turnOn()
        #expect(try String(contentsOf: link.file, encoding: .utf8) == "mine")
        try FileManager.default.removeItem(at: service)
        try FileManager.default.removeItem(at: link.file)
        try FileManager.default.createSymbolicLink(atPath: link.file.path, withDestinationPath: "/bin/echo")
        #expect(link.state == .foreign)
        try FileManager.default.removeItem(at: link.file)
        try CommandLink(to: release("Downloads"), user: user).turnOn()
        #expect(link.state == .otherCopy)
        try link.turnOn()
        #expect(link.state == .on)
    }

    @Test("Asks the shell where it looks, and doesn't wait for one that never answers")
    func path() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        let folder = link.file.deletingLastPathComponent().path
        func shell(_ name: String, _ script: String) throws -> String {
            let file = user.appending(path: name)
            try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
            chmod(file.path, 0o755)
            return file.path
        }
        // With its last argument, as a real one does it.
        // Some print a lot when they start.
        let run = "head -c 200000 /dev/zero | tr '\\0' x; PATH=/bin:\(folder) exec /bin/sh -c \"$4\""
        #expect(await link.missingPath(shell: try shell("zsh", run)) == nil)
        let without = "PATH=/bin:/usr/bin exec /bin/sh -c \"$4\""
        #expect(await link.missingPath(shell: try shell("zsh", without))?.hasSuffix(">> ~/.zshrc") == true)
        #expect(
            await link.missingPath(shell: try shell("bash", without))?.hasSuffix(">> ~/.bash_profile") == true
        )
        try Data().write(to: user.appending(path: ".profile"))
        #expect(
            await link.missingPath(shell: try shell("bash", without))?.hasSuffix(">> ~/.profile") == true,
            "a new .bash_profile would keep it from being read")
        let began = ContinuousClock.now
        #expect(
            await link.missingPath(shell: try shell("fish", "sleep 30"), patience: .milliseconds(300))
                == "fish_add_path ~/.local/bin")
        #expect(ContinuousClock.now - began < .seconds(20))
        #expect(await link.missingPath(shell: "/nowhere/zsh") != nil)
    }

    @Test("Only a copy with the programs in it, in a place that stays, installs the service")
    func programs() async throws {
        defer { remove() }
        let home = BullpenHome(environment: ["BULLPEN_HOME": user.appending(path: "home").path])
        let agents = user.appending(path: "LaunchAgents")
        func setup(_ folder: String, isThere: Bool = true) throws -> AppSetup {
            let command = release(folder).command
            if isThere {
                try FileManager.default.createDirectory(
                    at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: command)
                chmod(command.path, 0o755)
            }
            return AppSetup(home: home, program: command.path, user: user, agents: agents)
        }
        let source = try setup("built", isThere: false)
        #expect(!source.hasPrograms && source.obstacle == nil && !source.isInstalled)
        await #expect(throws: ServiceAgent.Failure.self) { try await source.start() }
        #expect(try setup("Applications").hasPrograms && setup("Applications").obstacle == nil)
        let download = try setup("AppTranslocation/one/d")
        #expect(download.obstacle?.contains("Move Bullpen to your Applications folder") == true)
        await #expect(throws: ServiceAgent.Failure.self) { try await download.start() }
        await #expect(throws: ServiceAgent.Failure.self) { try await download.connect { _ in } }
        #expect(!FileManager.default.fileExists(atPath: agents.path), "nothing was installed")
        #expect(download.command == nil, "a second service has no command of its own")
    }
}
