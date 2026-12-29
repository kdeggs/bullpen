import ArgumentParser
import BullpenCore
import BullpenProtocol
import BullpenSetup
import Foundation

struct UninstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall", abstract: "Remove Bullpen from this Mac.",
        discussion: """
            Removes the service, this command, the queue with its history and logs, the settings and feedback drafts.
            It can't be undone. Rendered frames stay, and so do frames that were replaced.
            """)

    @Flag(name: .long, help: "Also cancel jobs that haven't ended. Their finished frames stay.")
    var cancelJobs = false
    @OptionGroup var sender: AsOption

    func run() async throws {
        let home = Service.home
        let agent = ServiceAgent(home: home)
        let installed = agent.program
        guard
            agent.isInstalled || agent.isLoaded || FileManager.default.fileExists(atPath: home.path)
                || ServiceCommand.besideThis().flatMap(InstalledPrograms.init) != nil
        else { return Out.line("Bullpen isn't installed.") }
        guard let service = ServiceCommand.besideThis() ?? installed,
            FileManager.default.isExecutableFile(atPath: service)
        else {
            throw ServiceAgent.Failure(
                description:
                    "The service program is missing, so nothing was removed. To repair Bullpen, install it "
                    + "again")
        }
        try await end()
        try await agent.remove()
        let report: RemovalReport
        do {
            report = try Self.removeData(with: service, givingUp: cancelJobs)
            if report.unfinished > 0, !cancelJobs { throw Self.refusal(report.unfinished) }
        } catch {
            // The queue goes last, so the service can go on with it.
            if let installed { try await agent.install(program: installed) }
            throw error
        }
        // Another folder is a second Bullpen that shares the programs with the usual one.
        if home.isUsual {
            for programs in Set([service, installed].compactMap(\.self).compactMap(InstalledPrograms.init)) {
                try programs.remove()
            }
        }
        for line in Self.words(for: report, home: home) { Out.line(line) }
    }

    /// Cancels what is left, or refuses while there is something.
    private func end() async throws {
        // Without an answer, the queue file says later what is left.
        guard let status = try? await Service.ask(StatusAsk()) else { return }
        let left = status.rendering + status.line
        guard !left.isEmpty else { return }
        guard cancelJobs else { throw Self.refusal(left.count) }
        let me = sender.sender
        if me.isPerson != true, let other = left.first(where: { $0.submittedBy != me.name }) {
            throw Problem(
                .needsApproval,
                "Job \(other.job) belongs to \(other.submittedBy). Only the owner of this Mac can cancel it")
        }
        for job in left { _ = try await Service.ask(ControlAsk(job: job.job, action: .cancel, sender: me)) }
    }

    static func refusal(_ count: Int) -> Problem {
        Problem(
            .notPossibleNow,
            "\(Words.count(count, "job")) \(count == 1 ? "hasn't" : "haven't") ended, so nothing was removed.\n"
                + "To cancel \(count == 1 ? "it" : "them") and uninstall:  bullpen uninstall --cancel-jobs")
    }

    private static func removeData(with service: String, givingUp: Bool) throws -> RemovalReport {
        let process = Process()
        let (output, problems) = (Pipe(), Pipe())
        process.executableURL = URL(filePath: service)
        process.arguments = ["--remove-data"] + (givingUp ? ["--cancel-jobs"] : [])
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
            throw ServiceAgent.Failure(description: "The queue couldn't be removed: \(reason)")
        }
        return report
    }

    static func words(for report: RemovalReport, home: BullpenHome) -> [String] {
        var lines = ["Bullpen is uninstalled. Rendered frames are where they were."]
        func list(_ title: String, _ folders: [String]) {
            if !folders.isEmpty { lines += ["", title] + folders.map { "  \($0.tilde)" } }
        }
        list("Replaced frames are still in the hidden .bullpen folder of:", report.foldersWithFrames)
        list(
            "A hidden .bullpen folder may be left in these folders, which couldn't be opened:",
            report.foldersNotReached)
        list("Files that aren't from Bullpen are still in:", report.hasOtherFiles ? [home.path] : [])
        return lines
    }
}
