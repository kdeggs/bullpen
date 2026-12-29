import ArgumentParser
import BullpenCore
import BullpenProtocol
import BullpenSetup
import Foundation

struct MacCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mac", abstract: "Show GPU, CPU, memory, temperature and power.")
    @OptionGroup var common: Common

    func run() async throws {
        let report = try await Service.ask(MacAsk())
        if common.json { return try printJSON(report) }
        Out.line(Self.text(report, .usual()))
    }

    static func text(_ mac: MacReport, _ style: Style) -> String {
        let about = [mac.chip, "\(Words.memory(mac.memoryTotalBytes))", mac.system].compactMap { $0 }
        var lines = [
            "\(style.bold(mac.model ?? "This Mac"))   \(style.dim(about.joined(separator: ", ")))", "",
        ]
        func row(_ name: String, _ part: Double?, _ text: String?) {
            guard let part, let text else { return }
            lines.append("\(name.padded(16))\(style.bar(part, width: 30))  \(style.bold(text))")
        }
        func percent(_ number: Double) -> String { "\(Int(number.rounded()))%" }
        row("GPU", mac.gpuPercent.map { $0 / 100 }, mac.gpuPercent.map(percent))
        let used = mac.memoryUsedBytes ?? (mac.memoryTotalBytes - mac.memoryAvailableBytes)
        let total = Words.memory(mac.memoryTotalBytes)
        row(
            "Memory", Double(used) / Double(max(1, mac.memoryTotalBytes)), "\(Words.memory(used)) of \(total)"
        )
        row("CPU", mac.cpuPercent.map { $0 / 100 }, mac.cpuPercent.map(percent))
        if let free = mac.diskFreeBytes, let all = mac.diskTotalBytes, all > 0 {
            row("Disk", 1 - Double(free) / Double(all), "\(Words.disk(free)) free of \(Words.disk(all))")
        }
        var more: [String] = []
        func field(_ name: String, _ parts: [String?]) {
            let parts = parts.compactMap { $0 }
            if !parts.isEmpty { more.append("\(name.padded(16))\(parts.joined(separator: "   "))") }
        }
        func value(_ number: Double?, _ unit: String, _ of: String) -> String? {
            number.map { "\(style.bold("\(Int($0.rounded())) \(unit)")) \(style.dim(of))" }
        }
        field(
            "Temperature", [value(mac.gpuTemperature, "°C", "GPU"), value(mac.cpuTemperature, "°C", "CPU")])
        field(
            "Fans",
            (mac.fans ?? []).map {
                style.bold(
                    $0.rpm == 0
                        ? "off" : "\($0.rpm.formatted(.number.locale(Locale(identifier: "en_US")))) rpm")
            })
        field(
            "Power",
            [
                value(mac.gpuWatts, "W", "GPU"), value(mac.cpuWatts, "W", "CPU, may be an estimate"),
                value(mac.systemWatts, "W", "whole Mac"),
            ])
        field(
            "Battery",
            [
                mac.batteryPercent.map {
                    "\(style.bold("\($0)%"))\(style.dim(mac.isOnBattery == true ? " on battery" : " on power"))"
                }
            ])
        if mac.areGPUResetsHidden == true {
            field("GPU reset", ["Unknown. Only an administrator's account can read the reports of macOS"])
        } else {
            field("GPU reset", [mac.gpuResetAt.map { "Last one \(Reading.day($0))" }])
        }
        if !more.isEmpty { lines += [""] + more }
        if !mac.rendering.isEmpty {
            lines += ["", style.bold("Using the GPU")]
            lines += mac.rendering.map {
                "  \($0.name.padded(18))\(style.dim($0.job.map { "job \($0)" } ?? "started outside Bullpen"))"
            }
        }
        if let hold = mac.hold { lines += ["", style.warn(hold)] }
        return lines.joined(separator: "\n")
    }
}

struct SettingsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "settings", abstract: "Show or change limits.",
        discussion: "  bullpen settings memory-free 12GB")
    @Argument(help: "The setting to show or change.") var name: String?
    @Argument(help: "Its new value.") var value: String?
    @OptionGroup var common: Common

    func run() async throws {
        let answer = try await Service.ask(SettingsAsk(name: name, value: value))
        if common.json { return try printJSON(answer) }
        let style = Style.usual()
        Out.line(Self.text(answer, style))
        if name == nil { Out.line("\n\(style.dim("To change one:  "))bullpen settings memory-free 12GB") }
    }

    static func text(_ answer: SettingsAsk.Answer, _ style: Style) -> String {
        func width(_ least: Int, _ text: (SettingsAsk.Setting) -> String) -> Int {
            max(least, (answer.settings.map { text($0).count }.max() ?? 0) + 3)
        }
        let (titles, values) = (width(28, \.title), width(18, \.text))
        return answer.settings.map {
            "\($0.title.padded(titles))\(style.bold($0.text.padded(values)))\(style.dim($0.name))"
        }.joined(separator: "\n")
    }
}

struct ServiceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "service", abstract: "Install, restart or remove the background service.",
        subcommands: [Install.self, Restart.self, Remove.self, Status.self], defaultSubcommand: Status.self)

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install the service, or update it to this version.",
            discussion: """
                It runs in your own account, starts when you log in, and needs no administrator.

                An update waits until renders have finished their frame and commands in one piece have ended. If the new
                version doesn't start, the version before comes back with the same queue.
                """)
        @Option(name: .long, help: "Where bullpend is, if it isn't beside this command.") var program: String?
        @Flag(
            name: .long,
            help: "Don't wait. A frame in progress may be lost, and so may a command in one piece.")
        var now = false

        func run() async throws {
            guard
                let program = program.map({
                    JobOptions.whole($0, in: FileManager.default.currentDirectoryPath)
                })
                    ?? ServiceCommand.besideThis()
            else {
                throw ServiceAgent.Failure(
                    description: "bullpend isn't beside this command. Say where it is with --program")
            }
            let agent = ServiceAgent(home: Service.home)
            let claim = try agent.claimToInstall()
            if !now, agent.isLoaded { try await waitForRoom() }
            // It takes seconds, and stopping halfway would leave the queue without a service.
            for number in [SIGINT, SIGTERM, SIGHUP] { signal(number, SIG_IGN) }
            try await agent.install(program: program, under: claim)
            Out.line(Style.usual().good("The Bullpen service is running."))
        }
    }

    /// Returns when nothing is cut off any more. If this command ends before, the queue goes on by itself.
    static func waitForRoom() async throws {
        let style = Style.usual(for: STDERR_FILENO)
        var last: [String] = []
        while true {
            let answer = await UninstallCommand.within(.seconds(30)) { () -> [JobReport]? in
                do { return try await Service.ask(UpdateAsk()).waitsFor } catch Client.Unreachable.notRunning
                {
                    // It crashed, and what it started goes on without it.
                    return []
                } catch { return nil }
            }
            guard let left = answer ?? nil else {
                throw ServiceAgent.Failure(
                    description:
                        "The service doesn't say what is running, so nothing was installed. To install it anyway, "
                        + "which may cut off a frame:  bullpen service install --now")
            }
            guard !left.isEmpty else { return }
            let words = left.map { job in
                job.framesTotal == nil ? "\(job.name) to end" : "\(job.name) to finish its frame"
            }
            if words != last {
                Out.aside(
                    "Waiting for \(words.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))). "
                        + style.dim("Ctrl-C calls the update off."))
                last = words
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    struct Restart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restart the service. Renders finish their frame and go on.")
        func run() async throws {
            let agent = ServiceAgent(home: Service.home)
            let claim = try agent.claimToInstall()
            defer { withExtendedLifetime(claim) {} }
            try await agent.restart()
            Out.line(Style.usual().good("The Bullpen service is running."))
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove the service. The queue, its history and all frames stay.")
        func run() async throws {
            let agent = ServiceAgent(home: Service.home)
            guard agent.isInstalled || agent.isLoaded else {
                return Out.line("The Bullpen service isn't installed.")
            }
            let claim = try agent.claimToInstall()
            defer { withExtendedLifetime(claim) {} }
            try await agent.remove()
            Out.line(
                "The Bullpen service is gone. The queue and its history are still in \(Service.home.path.tilde)"
            )
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show whether the service runs.")
        @OptionGroup var common: Common
        func run() async throws {
            let about = try await Service.ask(AboutAsk())
            if common.json { return try printJSON(about) }
            let style = Style.usual()
            Out.line(
                "\(style.good("Running."))\(style.dim(" Version \(about.version), process \(about.process)."))"
            )
            if about.version != Bullpen.version {
                Out.line(
                    style.warn(
                        "This command is version \(Bullpen.version). To update the service:  bullpen service install"
                    ))
            }
        }
    }

    /// Beside the command, or where an installed copy keeps it.
    static func besideThis() -> String? {
        guard let command = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
        else { return nil }
        return ["bullpend", "../libexec/bullpen/bullpend"].map {
            command.appending(path: $0).standardized.path(percentEncoded: false)
        }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

enum StartScreen {
    static func show() async throws {
        let style = Style.usual()
        let status = try? await Service.ask(StatusAsk())
        let mac = try? await Service.ask(MacAsk())
        // The art is for people. A script that calls this gets the words.
        if isatty(STDOUT_FILENO) == 1 {
            let running = status?.rendering.first
            let progress = running.flatMap { job in
                job.framesTotal.map { Double(job.framesDone ?? 0) / Double(max(1, $0)) }
            }
            let isColored = style.isColored && ProcessInfo.processInfo.environment["COLORTERM"] != nil
            Out.line("\n" + Banner.text(progress: progress, isColored: isColored) + "\n")
        }
        var about = "\(style.bold("Version \(Bullpen.version)"))"
        if let mac {
            let words = [mac.model, mac.chip, Words.memory(mac.memoryTotalBytes), mac.system].compactMap {
                $0
            }
            about += "   " + style.dim(words.joined(separator: ", "))
        }
        Out.line(about)
        if let status {
            Out.line(
                "\(style.good("\(status.rendering.count) rendering"))\(style.dim(", \(status.line.count) waiting"))"
            )
        } else {
            do { _ = try Service.connect() } catch let why as Client.Unreachable {
                Out.line(style.warn(Service.explain(why)))
            }
        }
        Out.line("\n\(style.bold("Commands"))")
        for (name, words) in commands { Out.line("  \(name.padded(22))\(style.dim(words))") }
        Out.line("\n\(style.dim("For all of them:  "))bullpen --help")
    }

    static let commands = [
        ("add -- <command>", "Add a job to the queue"),
        ("run -- <command>", "Run a command with a log, retries and resume"),
        ("turn -- <command>", "Run your own script once the Mac has room"),
        ("watch <folder>", "Follow a render that is already running"),
        ("status", "Show the queue"),
        ("show <job>", "Show a job: note, command, output, log and progress"),
        ("wait <job>", "Return when a job finishes, fails or needs somebody"),
        ("mac", "Show GPU, CPU, memory, temperature and power"),
        ("settings", "Show or change limits"),
        ("guide", "Show how scripts and AI agents use Bullpen"),
    ]
}
