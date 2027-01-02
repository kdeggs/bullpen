import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation
import Synchronization
import Testing

@testable import BullpenSetup

private let program = ProcessInfo.processInfo.environment["BULLPEN_TRY_INSTALL"]

/// What installs, updates and removes a Bullpen on this Mac. One after the other, because only one program at a time may do
/// that.
@Suite("On this Mac", .serialized) struct RealTests {}

extension RealTests {
    /// Installs a second, separate Bullpen with launchd, and takes it off again. It has to be asked for, because it adds a
    /// background service to this Mac for a minute: `BULLPEN_TRY_INSTALL=<path of bullpend> make test`.
    @Suite("Installing for real", .serialized, .enabled(if: program != nil), .timeLimit(.minutes(3)))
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
                leave(agent)
                for name in (try? FileManager.default.contentsOfDirectory(atPath: home.logs.path)) ?? [] {
                    chflags(home.logs.appending(path: name).path, 0)
                }
                try? FileManager.default.removeItem(at: home.folder)
            }
            try await agent.install(program: try #require(program))
            #expect(agent.isInstalled && agent.isLoaded)
            #expect(try await ask(AboutAsk()).isOnTrial == nil, "jobs start right away")
            for (name, value) in [
                ("memory-free", "2GB"), ("in-use", "no-limits"), ("battery", "off"), ("disk-free", "1MB"),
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
                sleep = ProcessTable.now()?.processes.first {
                    $0.parent == service && $0.arguments?.last == "60"
                }
                return sleep != nil
            }
            let render = try #require(sleep?.identity)

            #expect(kill(service, SIGKILL) == 0)
            try await waitUntil("the service is back") { try await ask(AboutAsk()).process != service }
            #expect(
                ProcessTable.identity(of: render.pid) == render,
                "macOS ended the render along with the service")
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
            try await waitUntil("the turn is over") { !turn.isRunning }
            #expect(!agent.isInstalled && !agent.isLoaded)
            #expect(throws: Client.Unreachable.notRunning) { try Client(path: home.socket) }
            #expect(!FileManager.default.fileExists(atPath: home.path))
        }

        @Test(
            "A version that crashes, never answers or changes the queue is undone, with the queue as it was",
            arguments: [
                "exit 1", "exec /bin/sleep 600",
                "/usr/bin/sqlite3 \"$BULLPEN_HOME/bullpen.sqlite\" 'PRAGMA user_version = 99; DELETE FROM job'; exec /bin/sleep 600",
            ])
        func brokenVersion(_ script: String) async throws {
            let agent = ServiceAgent(home: home)
            let other = URL(filePath: "/tmp/\(home.folder.lastPathComponent)-new")
            defer {
                leave(agent)
                for folder in [home.folder, other] { try? FileManager.default.removeItem(at: folder) }
            }
            let good = try #require(program)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let broken = other.appending(path: "bullpend")
            try Data("#!/bin/sh\n\(script)\n".utf8).write(to: broken)
            chmod(broken.path, 0o755)
            func endWhileItTries() async throws {
                let install = try bullpen("service", "install", "--program", broken.path)
                try await waitUntil("it is on trial") { Versions(home: home).isOnTrial }
                #expect(
                    try bullpen("service", "install", "--program", good).wait() != 0, "one install at a time")
                kill(install.processIdentifier, SIGKILL)
                _ = install.wait()
            }

            // The very first install doesn't work, and nobody finishes it.
            try await endWhileItTries()
            #expect(try bullpen("uninstall").wait() == 0)
            #expect(
                !agent.isInstalled && !agent.isLoaded && !FileManager.default.fileExists(atPath: home.path))

            try await agent.install(program: good)
            var add = AddAsk(command: ["/bin/echo"], directory: "/", environment: [:], sender: me)
            add.placement = .byHand(.hold)
            let job = try await ask(add).job
            let failure = await #expect(throws: ServiceAgent.Failure.self) {
                try await agent.install(program: broken.path, patience: .seconds(3))
            }
            #expect(
                failure?.description.hasPrefix(
                    "The new version didn't start, so Bullpen went back to the previous one") == true)
            #expect(try await ask(ShowAsk(job: job)).state == .held)
            #expect(!Versions(home: home).isOnTrial)

            // An uninstall that fails must not take the service away.
            try FileManager.default.createDirectory(at: home.feedback, withIntermediateDirectories: true)
            let stuck = home.feedback.appending(path: "1.json").path
            FileManager.default.createFile(atPath: stuck, contents: nil)
            #expect(chflags(stuck, UInt32(UF_IMMUTABLE)) == 0)
            _ = try await ask(ControlAsk(job: job, action: .cancel, sender: me))
            #expect(try bullpen("uninstall").wait() == 3)
            #expect(chflags(stuck, 0) == 0)
            #expect(try await ask(ShowAsk(job: job)).name == "echo")
            add.placement = .byHand(.hold)
            let kept = try await ask(add).job

            // Somebody ends the install while the broken one is tried. The next one finds the queue as it was.
            try await endWhileItTries()
            // The jobs that haven't ended are the ones from before it, whatever it did to the queue.
            #expect(try bullpen("uninstall").wait() != 0)
            #expect(try await ask(ShowAsk(job: kept)).state == .held)

            // The same, but it ends before launchd hears of the new version. The one before starts at the next login.
            try await agent.remove()
            try Versions(home: home).stage(broken.path)
            try Versions(home: home).saveQueue()
            try Data("damaged".utf8).write(to: home.folder.appending(path: "bullpen.sqlite"))
            try await agent.start(.seconds(20))
            #expect(try await ask(ShowAsk(job: kept)).state == .held)
            #expect(!Versions(home: home).isOnTrial)
            await #expect(throws: ServiceAgent.Failure.self) {
                try await agent.install(program: broken.path, patience: .seconds(3))
            }
            #expect(
                try await ask(ShowAsk(job: kept)).state == .held,
                "the one to go back to is still the good one")

            // Somebody took the service off before. Then none is left when nothing works.
            try await agent.remove()
            try await endWhileItTries()
            await #expect(throws: ServiceAgent.Failure.self) {
                try await agent.install(program: broken.path, patience: .seconds(3))
            }
            #expect(!agent.isInstalled && !agent.isLoaded)

            // From there, a good one can be installed again.
            try await agent.install(program: good)
            #expect(agent.origin == good)
            #expect(try await ask(ShowAsk(job: kept)).state == .held)
            _ = try await ask(ControlAsk(job: kept, action: .cancel, sender: me))
            #expect(try bullpen("uninstall").wait() == 0)
            #expect(
                try FileManager.default.contentsOfDirectory(
                    atPath: agent.file.deletingLastPathComponent().path
                )
                .allSatisfy { !$0.hasPrefix(agent.label) })
            #expect(!FileManager.default.fileExists(atPath: home.path))
        }

        @Test("While a version is on trial it starts nothing, and it stays once it is confirmed")
        func trial() async throws {
            let agent = ServiceAgent(home: home)
            defer {
                leave(agent)
                try? FileManager.default.removeItem(at: home.folder)
            }
            try await agent.install(program: try #require(program))
            for (name, value) in [("memory-free", "2GB"), ("in-use", "no-limits"), ("disk-free", "1MB")] {
                _ = try await ask(SettingsAsk(name: name, value: value))
            }
            // As after an install that was interrupted.
            try await agent.remove()
            #expect(throws: Client.Unreachable.notRunning) { try Client(path: home.socket) }
            try Versions(home: home).stage(try #require(program))
            try Versions(home: home).saveQueue()
            try Versions(home: home).swap()
            try await agent.start(.seconds(20))
            #expect(try await ask(AboutAsk()).isOnTrial == true)
            var add = AddAsk(command: ["/usr/bin/true"], directory: "/", environment: [:], sender: me)
            (add.workload, add.memoryBytes) = (.cpu, 1 << 20)
            let job = try await ask(add).job
            _ = try await ask(UpdateAsk(isCalledOff: true))
            try await Task.sleep(for: .seconds(4))
            #expect(try await ask(ShowAsk(job: job)).reason == "Waiting while Bullpen updates")
            // It works, so what was added to its queue stays, also if somebody takes it off now.
            try await agent.remove()
            #expect(!Versions(home: home).isOnTrial)
            try await agent.install(program: try #require(program))
            try await waitUntil("the queue goes on") { try await ask(ShowAsk(job: job)).state == .finished }
            #expect(try bullpen("uninstall").wait() == 0)
            #expect(!FileManager.default.fileExists(atPath: home.path))
        }

        @Test("An update waits for a command in one piece, and a job that waits goes on afterwards")
        func updateWhileBusy() async throws {
            let agent = ServiceAgent(home: home)
            defer {
                leave(agent)
                try? FileManager.default.removeItem(at: home.folder)
            }
            try await agent.install(program: try #require(program))
            for (name, value) in [("memory-free", "2GB"), ("in-use", "no-limits"), ("disk-free", "1MB")] {
                _ = try await ask(SettingsAsk(name: name, value: value))
            }
            var add = AddAsk(command: ["/bin/sleep", "8"], directory: "/", environment: [:], sender: me)
            (add.workload, add.memoryBytes) = (.cpu, 1 << 20)
            let whole = try await ask(add).job
            try await waitUntil("it runs") { try await ask(ShowAsk(job: whole)).state == .rendering }
            let before = try await ask(AboutAsk()).process
            #expect(try bullpen("service", "install", "--program", try #require(program)).wait() == 0)
            #expect(try await ask(AboutAsk()).process != before)
            #expect(try await ask(ShowAsk(job: whole)).state == .finished)
            add.command = ["/usr/bin/true"]
            let next = try await ask(add).job
            try await waitUntil("the queue goes on") { try await ask(ShowAsk(job: next)).state == .finished }
            #expect(try bullpen("uninstall").wait() == 0)
        }

        @Test("The app installs the service, starts it again, and brings it along when it is moved")
        func fromTheApp() async throws {
            let agent = ServiceAgent(home: home)
            let files = FileManager.default
            try files.createDirectory(at: home.folder, withIntermediateDirectories: true)
            defer {
                leave(agent)
                try? files.removeItem(at: home.folder)
            }
            func app(_ folder: String) -> URL { home.folder.appending(path: "\(folder)/Bullpen.app") }
            func setup(_ folder: String) -> AppSetup {
                AppSetup(
                    home: home, program: app(folder).appending(path: "Contents/Helpers/bullpen").path,
                    user: home.folder.appending(path: "user"), hasCommand: true)
            }
            let helpers = app("My Apps").appending(path: "Contents/Helpers")
            try files.createDirectory(at: helpers, withIntermediateDirectories: true)
            for name in ["bullpen", "bullpend"] {
                try files.copyItem(
                    at: URL(filePath: try #require(program)).deletingLastPathComponent().appending(
                        path: name),
                    to: helpers.appending(path: name))
            }
            try await setup("My Apps").start()
            try #require(setup("My Apps").command).turnOn()
            #expect(agent.origin == helpers.appending(path: "bullpend").path)
            for (name, value) in [
                ("memory-free", "2GB"), ("in-use", "no-limits"), ("battery", "off"), ("disk-free", "1MB"),
            ] {
                _ = try await ask(SettingsAsk(name: name, value: value))
            }
            var add = AddAsk(command: ["/bin/sleep", "6"], directory: "/", environment: [:], sender: me)
            (add.workload, add.memoryBytes) = (.cpu, 1 << 20)
            let job = try await ask(add).job
            try await waitUntil("the job runs") { try await ask(ShowAsk(job: job)).state == .rendering }

            try files.createDirectory(
                at: home.folder.appending(path: "Moved"), withIntermediateDirectories: true)
            try files.moveItem(at: app("My Apps"), to: app("Moved"))
            let moved = setup("Moved")
            #expect(moved.command?.state == .otherCopy)
            // Called off while it waits: the queue goes on.
            let before = try await ask(AboutAsk()).process
            let calledOff = Task { try await moved.connect { _ in } }
            try await Task.sleep(for: .seconds(1))
            calledOff.cancel()
            await #expect(throws: (any Error).self) { try await calledOff.value }
            #expect(try await ask(AboutAsk()).process == before)
            #expect(try await ask(ShowAsk(job: job)).state == .rendering)
            // Nothing is cut off.
            let heard = Mutex([String]())
            try await moved.connect { names in heard.withLock { $0 += names } }
            #expect(heard.withLock { $0 }.first?.hasSuffix("to end") == true)
            #expect(try await ask(AboutAsk()).process != before)
            #expect(try await ask(ShowAsk(job: job)).state == .finished)
            #expect(agent.origin?.hasPrefix(app("Moved").path) == true && moved.command?.state == .on)

            // A service that isn't running, and somebody who has lost patience by the time it starts.
            let end = Process()
            end.executableURL = URL(filePath: "/bin/launchctl")
            end.arguments = ["bootout", "gui/\(getuid())/\(agent.label)"]
            try end.run()
            _ = end.wait()
            try await waitUntil("it has ended") { !agent.isLoaded }
            let start = Task { try await moved.start() }
            start.cancel()
            try await start.value
            #expect(try await ask(ShowAsk(job: job)).state == .finished)
            #expect(try bullpen("uninstall").wait() == 0)
            #expect(!agent.isInstalled)
        }

        /// After a failure the service is still there.
        private func leave(_ agent: ServiceAgent) {
            guard agent.isInstalled || agent.isLoaded else { return }
            let end = Process()
            end.executableURL = URL(filePath: "/bin/launchctl")
            end.arguments = ["bootout", "gui/\(getuid())/\(agent.label)"]
            try? end.run()
            _ = end.wait()
            try? FileManager.default.removeItem(at: agent.file)
        }

        /// The command that comes with this service.
        private func bullpen(_ arguments: String...) throws -> Process {
            let process = Process()
            process.executableURL = URL(filePath: try #require(program)).deletingLastPathComponent()
                .appending(path: "bullpen")
            process.arguments = arguments
            process.environment = [
                "BULLPEN_HOME": home.path, "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin",
            ]
            process.currentDirectoryURL = URL(filePath: "/tmp")
            process.standardInput = FileHandle.nullDevice
            try process.run()
            return process
        }
    }
}

extension Process {
    fileprivate func wait() -> Int32 {
        // `waitUntilExit` never returns once the test has moved on to another thread.
        while isRunning { usleep(50_000) }
        return terminationStatus
    }
}
