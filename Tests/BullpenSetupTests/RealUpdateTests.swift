import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenSetup

private let program = ProcessInfo.processInfo.environment["BULLPEN_TRY_INSTALL"]

extension RealTests {
    /// An installed copy updates itself with releases that are made here, beside whatever else is installed on this Mac. Like
    /// `RealInstallTests`, it has to be asked for.
    @Suite("Updating for real", .serialized, .enabled(if: program != nil), .timeLimit(.minutes(5)))
    struct RealUpdateTests {
        private let root = URL(
            filePath: "/tmp/bullpen-\(UInt32.random(in: 0 ... .max))", directoryHint: .isDirectory)
        private var home: BullpenHome { BullpenHome(environment: ["BULLPEN_HOME": root.path + "/home"]) }
        private var app: URL { root.appending(path: "Applications/Bullpen.app") }
        private let me = Sender(name: "Test", isPerson: true)

        private var environment: [String: String] {
            [
                "BULLPEN_HOME": home.path, "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin",
                "BULLPEN_TEST_FEED": root.appending(path: "feed").absoluteString,
                "BULLPEN_TEST_SIGNER": #"identifier "dev.bullpen.app""#,
            ]
        }

        @discardableResult
        private func run(_ words: [String], _ more: [String: String] = [:]) throws -> (
            code: Int32, text: String
        ) {
            let process = Process()
            let output = Pipe()
            (process.executableURL, process.arguments) = (URL(filePath: words[0]), Array(words.dropFirst()))
            process.environment = environment.merging(more) { $1 }
            process.currentDirectoryURL = root
            (process.standardOutput, process.standardError) = (output, output)
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
            while process.isRunning { usleep(20_000) }
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        private func bullpen(_ words: String..., as more: [String: String] = [:]) throws -> (
            code: Int32, text: String
        ) {
            try run([app.appending(path: "Contents/Helpers/bullpen").path] + words, more)
        }

        private func make(_ version: String, at app: URL, service: String) throws {
            let files = FileManager.default
            for folder in ["MacOS", "Helpers"] {
                try files.createDirectory(
                    at: app.appending(path: "Contents/\(folder)"), withIntermediateDirectories: true)
            }
            try PropertyListSerialization.data(
                fromPropertyList: [
                    "CFBundleIdentifier": "dev.bullpen.app", "CFBundleExecutable": "Bullpen",
                    "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version,
                ], format: .xml, options: 0
            ).write(to: app.appending(path: "Contents/Info.plist"))
            let command = URL(filePath: try #require(program)).deletingLastPathComponent().appending(
                path: "bullpen"
            ).path
            for (name, source) in [
                ("MacOS/Bullpen", "/usr/bin/true"), ("Helpers/bullpen", command),
                ("Helpers/bullpend", service),
            ] {
                let file = app.appending(path: "Contents/\(name)").path
                try files.copyItem(atPath: source, toPath: file)
                // The name also makes one version differ from the next, because the programs in them are the same.
                #expect(
                    try run(["/usr/bin/codesign", "-f", "-s", "-", "-i", "v\(version).x", file]).code == 0)
            }
            #expect(
                try run(["/usr/bin/codesign", "-f", "-s", "-", "-i", "dev.bullpen.app", app.path]).code == 0)
        }
        private func publish(_ version: String, service: String) throws {
            let place = root.appending(path: "new-\(version)/Bullpen.app")
            try make(version, at: place, service: service)
            let archive = root.appending(path: "Bullpen-\(version).zip")
            #expect(
                try run(["/usr/bin/ditto", "-c", "-k", "--norsrc", "--keepParent", place.path, archive.path])
                    .code
                    == 0)
            let answer = try JSONSerialization.data(withJSONObject: [
                "tag_name": "v\(version)",
                "html_url": "https://github.com/kdeggs/bullpen/releases/tag/v\(version)",
                "body": "- Something new",
                "assets": [
                    [
                        "name": "Bullpen-\(version).zip", "browser_download_url": archive.absoluteString,
                        "size": try Data(contentsOf: archive).count,
                    ]
                ],
            ])
            let feed = root.appending(path: "feed/tags")
            try FileManager.default.createDirectory(at: feed, withIntermediateDirectories: true)
            for name in ["../latest", "v\(version)"] { try answer.write(to: feed.appending(path: name)) }
        }
        private var installedVersion: String? { InstalledRelease(app: app).version?.description }

        private func ask<A: Ask>(_ ask: A) async throws -> A.Answer {
            try await Client(path: home.socket).ask(ask)
        }
        private func waitForEnd(_ seconds: Int = 100) async throws -> UpdateReport.Progress? {
            let folder = UpdateFolder(home: home)
            for _ in 0..<(seconds * 5) {
                if let progress = folder.progress, !progress.state.isUnderWay, !folder.isClaimed {
                    return progress
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            return folder.progress
        }

        @Test(
            "An installed release updates while a job renders, no frame is lost, and one that doesn't start is undone"
        )
        func update() async throws {
            let good = try #require(program)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer {
                _ = try? bullpen("uninstall", "--cancel-jobs")
                _ = try? run([
                    "/bin/launchctl", "bootout", "gui/\(getuid())/\(ServiceAgent(home: home).label)",
                ])
                try? FileManager.default.removeItem(at: ServiceAgent(home: home).file)
                try? FileManager.default.removeItem(at: root)
            }
            try make("0.0.9", at: app, service: good)
            #expect(try bullpen("service", "install").code == 0)
            for (name, value) in [
                ("memory-free", "2GB"), ("in-use", "no-limits"), ("disk-free", "1MB"), ("battery", "off"),
            ] {
                _ = try await ask(SettingsAsk(name: name, value: value))
            }
            // It writes down every frame that it begins, so that one that renders twice would show.
            try Data(
                "#!/bin/sh\necho $1 >> \"\(root.path)/begun\"\nsleep 1\necho frame $1 > \"$2/$1.txt\"\n".utf8
            )
            .write(to: root.appending(path: "render.sh"))
            chmod(root.appending(path: "render.sh").path, 0o755)
            var add = AddAsk(
                command: ["render"], directory: root.path, environment: ["PATH": "/usr/bin:/bin"], sender: me)
            (add.frameCommand, add.frames, add.folder) = (
                [root.path + "/render.sh", "{frame}", "{into}"], FrameSet(1...14), root.path + "/out"
            )
            (add.workload, add.memoryBytes, add.name) = (.cpu, 1 << 20, "Opening shot")
            let job = try await ask(add).job

            // Nobody has asked GitHub yet, and nobody does before the owner wants that.
            try await Task.sleep(for: .seconds(6))
            #expect(try await ask(UpdatesAsk()).lookedAt == nil)
            try publish("0.2.0", service: good)
            let found = try bullpen("update")
            #expect(found.code == 0 && found.text.contains("Version 0.2.0 is available."), "\(found.text)")
            #expect(found.text.contains("Something new") && found.text.contains("bullpen update --install"))

            // An agent only asks. The owner says yes, and the installer waits for the frame.
            let agent = try bullpen("update", "--install", "--why", "It is newer", as: ["CLAUDECODE": "1"])
            #expect(agent.code == 4 && agent.text.contains("bullpen requests"), "\(agent.text)")
            #expect(installedVersion == "0.0.9")
            let request = try #require(try await ask(RequestsAsk()).open.first)
            let before = try await ask(AboutAsk()).process
            _ = try await ask(AnswerRequestAsk(request: request.id, allows: true, sender: me))
            let end = try #require(try await waitForEnd())
            #expect(end.state == .updated && end.paused == ["Opening shot"], "\(end)")
            #expect(installedVersion == "0.2.0")
            let now = try await ask(UpdatesAsk())
            #expect(now.version == "0.2.0" && now.appVersion == nil)
            #expect(try await ask(AboutAsk()).process != before)
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path) == [
                    "Bullpen.app"
                ])
            for _ in 0..<600 where try await ask(ShowAsk(job: job)).state != .finished {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(try await ask(ShowAsk(job: job)).framesDone == 14)
            let begun = try String(contentsOf: root.appending(path: "begun"), encoding: .utf8).split(
                separator: "\n")
            #expect(begun.count == 14 && Set(begun).count == 14, "no frame is lost or rendered twice")

            // A version that ends right away. The queue and the app are as they were.
            try publish("0.3.0", service: "/usr/bin/false")
            _ = try await ask(UpdatesAsk(looks: true))
            _ = try await ask(UpdatesAsk(installs: "0.3.0", sender: me))
            let failed = try #require(try await waitForEnd())
            #expect(failed.state == .undone && failed.version == "0.3.0", "\(failed)")
            // The service that came back has nothing to add to that.
            try await Task.sleep(for: .seconds(8))
            #expect(UpdateFolder(home: home).progress == failed)
            #expect(try await ask(UpdatesAsk()).version == "0.2.0")
            #expect(installedVersion == "0.2.0" && InstalledRelease(app: app).newVersion == nil)
            #expect(try await ask(ShowAsk(job: job)).state == .finished)
            #expect(try bullpen("service", "log").text.contains("Update to version 0.3.0: undone"))

            // Cancelled while it waits for a command that takes long.
            try publish("0.4.0", service: good)
            var whole = AddAsk(command: ["/bin/sleep", "30"], directory: "/", environment: [:], sender: me)
            (whole.workload, whole.memoryBytes) = (.cpu, 1 << 20)
            let sleep = try await ask(whole).job
            for _ in 0..<100 where try await ask(ShowAsk(job: sleep)).state != .rendering {
                try await Task.sleep(for: .milliseconds(100))
            }
            _ = try await ask(UpdatesAsk(looks: true))
            _ = try await ask(UpdatesAsk(installs: "0.4.0", sender: me))
            for _ in 0..<100 where UpdateFolder(home: home).progress?.waitsFor.isEmpty != false {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(UpdateFolder(home: home).progress?.waitsFor == ["sleep to end"])
            _ = try await ask(UpdatesAsk(callsOff: true, sender: me))
            #expect(try await waitForEnd()?.state == .calledOff)
            #expect(installedVersion == "0.2.0")
            #expect(try await ask(ShowAsk(job: sleep)).state == .rendering, "the command goes on")
        }
    }
}
