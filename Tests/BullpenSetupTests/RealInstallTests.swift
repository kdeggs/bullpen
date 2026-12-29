import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenSetup

private let program = ProcessInfo.processInfo.environment["BULLPEN_TRY_INSTALL"]

/// Installs a second, separate Bullpen with launchd, and takes it off again. It has to be asked for, because it adds a
/// background service to this Mac for a minute: `BULLPEN_TRY_INSTALL=<path of bullpend> make test`.
@Suite("Installing for real", .enabled(if: program != nil), .timeLimit(.minutes(3)))
struct RealInstallTests {
    private let home = BullpenHome(environment: [
        "BULLPEN_HOME": "/tmp/bullpen-\(UInt32.random(in: 0 ... .max))"
    ])
    private let me = Sender(name: "Test", isPerson: true)

    private func ask<A: Ask>(_ ask: A) async throws -> A.Answer {
        try await Client(path: home.socket).ask(ask)
    }

    private func waitUntil(_ what: Comment, seconds: Int = 40, _ condition: () async throws -> Bool)
        async throws
    {
        for _ in 0..<(seconds * 10) {
            if (try? await condition()) == true { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record(what)
    }

    @Test("A render outlives a service that is killed, and the service comes back and finds it")
    func killed() async throws {
        let agent = ServiceAgent(home: home)
        defer {
            // Only after a failure is anything left.
            for name in (try? FileManager.default.contentsOfDirectory(atPath: home.logs.path)) ?? [] {
                chflags(home.logs.appending(path: name).path, 0)
            }
            try? FileManager.default.removeItem(at: home.folder)
        }
        try await agent.install(program: try #require(program))
        #expect(agent.isInstalled && agent.isLoaded)
        for (name, value) in [
            ("memory-free", "1MB"), ("in-use", "no-limits"), ("battery", "off"), ("disk-free", "1MB"),
        ] {
            _ = try await ask(SettingsAsk(name: name, value: value))
        }
        var add = AddAsk(command: ["/bin/sleep", "60"], directory: "/", environment: [:], sender: me)
        add.workload = .cpu
        add.memoryBytes = 1 << 20
        let job = try await ask(add).job
        let service = try await ask(AboutAsk()).process
        var sleep: RunningProcess?
        try await waitUntil("the job runs") {
            sleep = ProcessTable.now()?.processes.first { $0.parent == service && $0.arguments?.last == "60" }
            return sleep != nil
        }
        let render = try #require(sleep?.identity)

        #expect(kill(service, SIGKILL) == 0)
        try await waitUntil("the service is back") { try await ask(AboutAsk()).process != service }
        #expect(
            ProcessTable.identity(of: render.pid) == render, "macOS ended the render along with the service")
        #expect(
            try await ask(ShowAsk(job: job)).reason
                == "Bullpen restarted. The command it started before is still running")

        // The new one can still end it.
        _ = try await ask(ControlAsk(job: job, action: .cancel, sender: me))
        try await waitUntil("the render is gone") { ProcessTable.identity(of: render.pid) != render }

        try await agent.restart()
        #expect(try await ask(ShowAsk(job: job)).state == .cancelled)

        // Something that can't be deleted. The service comes back with its queue.
        let stuck = home.logs.appending(path: "job-\(job).log").path
        #expect(chflags(stuck, UInt32(UF_IMMUTABLE)) == 0)
        #expect(try bullpen("uninstall").wait() == 3)
        #expect(try await ask(ShowAsk(job: job)).state == .cancelled)
        #expect(chflags(stuck, 0) == 0)

        // A script in a turn that got it from an earlier service is ended by the command around it.
        let turn = try bullpen("turn", "--cpu", "--memory", "1MB", "--", "/bin/sleep", "61")
        try await waitUntil("the script runs") {
            try await ask(StatusAsk()).rendering.contains { $0.name.hasPrefix("sleep") }
        }
        try await agent.restart()
        #expect(try bullpen("uninstall").wait() == 1)
        // Two at once: one does it, and the other changes nothing.
        let both = try [
            bullpen("uninstall", "--cancel-jobs"), bullpen("uninstall", "--cancel-jobs"),
        ].map { $0.wait() }
        #expect(both.contains(0))
        #expect(!turn.isRunning)
        #expect(!agent.isInstalled && !agent.isLoaded)
        #expect(throws: Client.Unreachable.notRunning) { try Client(path: home.socket) }
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    /// The command that comes with this service.
    private func bullpen(_ arguments: String...) throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: try #require(program)).deletingLastPathComponent()
            .appending(path: "bullpen")
        process.arguments = arguments
        process.environment = ["BULLPEN_HOME": home.path, "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = URL(filePath: "/tmp")
        process.standardInput = FileHandle.nullDevice
        try process.run()
        return process
    }
}

extension Process {
    fileprivate func wait() -> Int32 {
        waitUntilExit()
        return terminationStatus
    }
}
