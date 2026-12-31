import AppKit
import ArgumentParser
import BullpenCore
import BullpenProtocol
import BullpenSetup
import Foundation

struct UninstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall", abstract: "Remove Bullpen from this Mac.",
        discussion: """
            This removes the app, this command, the background service, the queue with its history and logs, and your \
            settings, plug-ins and feedback drafts. It can't be undone. Your rendered frames aren't deleted, and neither are \
            previous versions of them.
            """)

    @Flag(name: .long, help: "Also cancel jobs that haven't ended. Their finished frames are kept.")
    var cancelJobs = false
    @OptionGroup var sender: AsOption

    func run() async throws {
        let home = Service.home
        let agent = ServiceAgent(home: home)
        let programs = Set(
            [ServiceCommand.besideThis(), agent.origin].compactMap(\.self).compactMap(InstalledPrograms.init)
        )
        // A copy that was downloaded is one app with everything in it.
        let releases = Set(
            [ServiceCommand.besideThis(), agent.origin].compactMap(\.self).compactMap(InstalledRelease.init))
        guard
            agent.isInstalled || agent.isLoaded || !programs.isEmpty || !releases.isEmpty
                || FileManager.default.fileExists(atPath: home.path)
        else { return Out.line("Bullpen isn't installed.") }
        guard let claim = agent.claim() else {
            throw Self.failure("Bullpen is already being installed or uninstalled")
        }
        defer { withExtendedLifetime(claim) {} }
        // An install that never worked is undone now, and then nothing tells any more that this folder is Bullpen's.
        let hadService = Versions(home: home).isThere
        // The jobs that count are the ones from before a version that doesn't work.
        try await agent.settle(under: claim)
        let (versions, origin) = (Versions(home: home), agent.origin)
        let isInstalled = agent.isInstalled || agent.isLoaded
        guard
            let service = [versions.executable, ServiceCommand.besideThis(), origin].compactMap(\.self).first(
                where: FileManager.default.isExecutableFile)
        else {
            throw Self.failure(
                "The service program is missing, so nothing was removed. Install Bullpen again and then uninstall it"
            )
        }

        // Everything that could be in the way is found before anything changes.
        if home.isUsual, let other = Self.other(agent.others, using: programs, releases) {
            throw Self.failure(
                "Another Bullpen uses these programs, so nothing was removed. Uninstall that one first:\n"
                    + "BULLPEN_HOME=\(ShowCommand.quoted([other.home])) bullpen uninstall")
        }
        if !isInstalled, (try? Service.connect()) != nil {
            throw Self.failure(
                "A Bullpen service that wasn't installed is running, so nothing was removed. Stop it first")
        }
        var ask = RemovalAsk(
            sender: sender.sender, givesUpJobs: cancelJobs, expectsQueue: isInstalled, onlyLooks: true)
        ask.hadService = hadService
        let found = try Self.remove(ask, with: service)
        if let problem = found.problem { throw problem }
        guard isInstalled || found.hasQueue || home.isUsual || hadService else {
            return Out.line("Bullpen isn't installed for \(home.path.tilde).")
        }
        try agent.checkAccess()
        if home.isUsual { try await Self.quitApp() }
        await Self.end(found.scripts, ask, with: service)

        let report: RemovalReport
        var guidesKept: [String] = []
        do {
            try await agent.remove()
            // Before the queue goes, because what Bullpen added is on record beside it.
            guidesKept = try Self.removeGuides(home)
            ask.onlyLooks = false
            report = try Self.remove(ask, with: service)
            if let problem = report.problem { throw problem }
        } catch {
            // The queue goes last. Unless it is gone, the service can go on with it.
            if isInstalled, !(agent.isInstalled && agent.isLoaded), !Self.isGone(ask, with: service) {
                let others = [ServiceCommand.besideThis(), origin].compactMap(\.self)
                if versions.hasProgram {
                    try await agent.putBack(from: origin)
                } else if let other = others.first(where: FileManager.default.isExecutableFile) {
                    // Its own copy is gone already.
                    try await agent.install(program: other, under: claim)
                }
            }
            throw error
        }
        for line in Self.words(for: report, home: home) { Out.line(line) }
        if !guidesKept.isEmpty {
            Out.line("\nYou added or changed the guide for agents yourself, so it was kept:")
            for file in guidesKept { Out.line("  \(file.tilde)") }
        }
        // Another folder is a second Bullpen that shares the programs with the usual one.
        guard home.isUsual else { return }
        for one in releases {
            do { try one.remove() } catch {
                throw Self.failure("The app couldn't be deleted: \(error)")
            }
        }
        for one in programs {
            do {
                try InstalledApp(programs: one).remove()
                try one.remove()
            } catch {
                throw Self.failure("The programs couldn't be deleted: \(error.localizedDescription)")
            }
        }
        do { try await InstalledApp.removeSettings() } catch {
            throw Self.failure("The settings of the app couldn't be deleted: \(error.localizedDescription)")
        }
    }

    /// The app would write its settings again when it ends. It asks first if it is exporting a video.
    private static func quitApp() async throws {
        func running() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: InstalledApp.identifier)
        }
        for app in running() { app.terminate() }
        let hasQuit = try await waitForQuit(
            until: { running().isEmpty },
            saying: {
                Out.aside("Waiting for the Bullpen app to quit. If it asks you something, answer it there.")
            })
        guard hasQuit else {
            throw failure("The Bullpen app is still open. Quit it, then uninstall again")
        }
    }

    /// On a busy Mac, or while the screen is locked, an app can take a while.
    ///
    /// - Parameter say: Called once if it takes longer than somebody would wait without wondering.
    static func waitForQuit(
        _ patience: Duration = .seconds(60), wondering: Duration = .seconds(2), until hasQuit: () -> Bool,
        saying say: () -> Void
    ) async throws -> Bool {
        let start = ContinuousClock.now
        var hasSaid = false
        while !hasQuit() {
            let waited = ContinuousClock.now - start
            guard waited < patience else { return false }
            if waited >= wondering, !hasSaid {
                hasSaid = true
                say()
            }
            try await Task.sleep(for: min(.milliseconds(100), patience))
        }
        return true
    }

    /// Another Bullpen that would be left without its programs.
    static func other(
        _ others: [(home: String, program: String)], using programs: Set<InstalledPrograms>,
        _ releases: Set<InstalledRelease> = []
    ) -> (home: String, program: String)? {
        others.first {
            InstalledPrograms(service: $0.program).map(programs.contains) == true
                || InstalledRelease(with: $0.program).map(releases.contains) == true
        }
    }

    /// Returns the ones that the owner has added or changed. A second Bullpen leaves those alone that it didn't add.
    private static func removeGuides(_ home: BullpenHome) throws -> [String] {
        let guide = AgentsCommand.guide
        return try AgentGuide.Agent.allCases.filter { home.isUsual || guide.hasAdded($0) }.compactMap {
            agent in
            switch guide.state(of: agent) {
            // Without the file, the folders that were made for it are still there.
            case .on, .outdated, .off: try guide.turnOff(agent)
            case .edited, .byHand: return guide.file(for: agent).path(percentEncoded: false)
            case .foreign: break
            }
            return nil
        }
    }

    private static func failure(_ words: String) -> ServiceAgent.Failure { .init(description: words) }

    /// Only the `bullpen turn` around a script can end it, and it hears that from the service.
    private static func end(_ scripts: [RemovalReport.Script], _ ask: RemovalAsk, with service: String) async
    {
        guard !scripts.isEmpty else { return }
        for script in scripts {
            _ = await Room.within(.seconds(5)) {
                try await Service.ask(ControlAsk(job: script.job, action: .cancel, sender: ask.sender))
            }
        }
        for _ in 0..<60 {
            guard let left = try? remove(ask, with: service).scripts, left.contains(where: \.isRunning) else {
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private static func remove(_ ask: RemovalAsk, with service: String) throws -> RemovalReport {
        let process = Process()
        let (output, problems) = (Pipe(), Pipe())
        process.executableURL = URL(filePath: service)
        process.arguments = ["--remove-data", String(decoding: try Wire.encode(ask), as: UTF8.self)]
        process.standardOutput = output
        process.standardError = problems
        try process.run()
        let answer = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        let problem = (try? problems.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
            let report = try? Wire.decoder.decode(RemovalReport.self, from: answer)
        else {
            let reason = String(decoding: problem, as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines)
            throw failure("Bullpen couldn't be removed: \(reason)")
        }
        return report
    }

    private static func isGone(_ ask: RemovalAsk, with service: String) -> Bool {
        var ask = ask
        (ask.onlyLooks, ask.expectsQueue) = (true, false)
        guard let report = try? remove(ask, with: service) else { return false }
        return !report.hasQueue && report.problem == nil
    }

    static func words(for report: RemovalReport, home: BullpenHome) -> [String] {
        var lines = ["Bullpen is uninstalled. Your rendered frames weren't touched."]
        func list(_ title: String, _ items: [String]) {
            guard !items.isEmpty else { return }
            // All of them, because the queue that knew them is gone.
            lines += ["", title] + items.map { "  \($0.tilde)" }
        }
        list("Still running, so stop them yourself:", report.scripts.filter(\.isRunning).map(\.name))
        list(
            "Replaced frames, or frames that never got into place, are still in the hidden .bullpen folder of:",
            report.foldersWithFrames)
        list(
            "A hidden .bullpen folder may be left in these folders, which have moved or can't be opened:",
            report.foldersNotReached)
        if report.isQueueUnreadable {
            lines += [
                "",
                "The queue couldn't be read. A render may still be running, and output folders may still have a "
                    + "hidden .bullpen folder.",
            ]
        }
        list("Files that aren't from Bullpen are still in:", report.hasOtherFiles ? [home.path] : [])
        return lines
    }
}
