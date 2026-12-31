import ArgumentParser
import BullpenCore
import BullpenProtocol
import BullpenSetup
import Foundation

struct UpdateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update", abstract: "Check for updates. Use --install to install one.",
        discussion: """
            Checks GitHub for the newest version and shows what changed. With --install, Bullpen downloads and checks \
            it, and then updates the app, this command and the service together.

            Renders pause after the current frame and resume after the update. If the new version doesn't start, Bullpen \
            goes back to the previous one with the same queue. Only the owner of this Mac can install an update, but \
            anyone can ask for one.
            """)
    @Flag(name: .long, help: "Install the newest version.") var install = false
    @Flag(name: .long, help: "Cancel an update that's still waiting.") var cancel = false
    @Option(name: .long, help: "Reason for the update, shown to the owner of this Mac.")
    var why: String?
    /// The service runs this, so that an update goes on while the service is replaced.
    @Option(name: .long, help: .hidden) var perform: String?
    @OptionGroup var who: AsOption
    @OptionGroup var common: Common

    func validate() throws {
        guard !(install && cancel) else { throw ValidationError("Choose --install or --cancel") }
        guard why == nil || install else { throw ValidationError("--why belongs to --install") }
    }

    func run() async throws {
        if let perform { return try await Self.perform(perform) }
        if cancel {
            _ = try await Service.ask(UpdatesAsk(callsOff: true, sender: who.sender))
            // Said only once it is true.
            let end = try await follow(isWatching: true)
            common.json ? try printJSON(end) : Out.line(Self.end(end, .usual()))
            guard end.state == .calledOff else { throw Ended(.failed) }
            return
        }
        let report = try await Service.ask(UpdatesAsk(looks: true))
        guard install else {
            if common.json { try printJSON(report) } else { Out.line(Self.text(report, .usual())) }
            if report.problem != nil { throw Ended(.failed) }
            return
        }
        guard let newest = report.newest else {
            if common.json { try printJSON(report) } else { Out.line(Self.text(report, .usual())) }
            guard report.problem == nil else { throw Ended(.failed) }
            return
        }
        if report.isBuiltFromSource || report.movedFrom != nil || report.appVersion != nil, !common.json {
            Out.line(Self.text(report, .usual()))
            throw Ended(.failed)
        }
        _ = try await WhyOption.explain(common) {
            try await Service.ask(UpdatesAsk(installs: newest.version, sender: who.sender, why: why))
        }
        let end = try await follow()
        if common.json {
            try printJSON(end)
        } else {
            Out.line(Self.end(end, .usual()))
        }
        guard end.state == .updated else { throw Ended(.failed) }
    }

    /// Says what the update does until it is over. The files say it, because the service ends in between.
    ///
    /// - Parameter isWatching: Whether it only waits for the end, without a way to stop it.
    private func follow(isWatching: Bool = false) async throws -> UpdateReport.Progress {
        let folder = UpdateFolder(home: Service.home)
        let isAsked = Locked(false)
        // Only a question to stop. Once it installs, it goes to its end.
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            isAsked.withLock { $0 = true }
            _ = folder.callOff()
        }
        source.resume()
        defer { source.cancel() }
        var said: String?
        let style = Style.usual(for: STDERR_FILENO)
        var quiet = 0
        while true {
            guard let progress = folder.progress else {
                throw Problem(.internalError, "There is no record of how the update ended")
            }
            guard progress.state.isUnderWay else { return progress }
            let words = Self.words(progress)
            if isWatching {
                // Nothing to say in between.
            } else if words != said {
                Out.aside(
                    words
                        + (progress.state == .installing
                            ? "" : " " + style.dim("Press Ctrl-C to cancel the update.")))
                said = words
            } else if isAsked.withLock({ $0 }), progress.state == .installing {
                Out.aside("The new version is already being installed, so it's too late to cancel.")
                isAsked.withLock { $0 = false }
            }
            // The program that installs may have been ended by force. The service notices within half a minute.
            quiet = folder.isClaimed ? 0 : quiet + 1
            if quiet > 400 {
                throw Problem(
                    .notPossibleNow,
                    "The update stopped, and the service didn't say why. The log may say more:  bullpen service log"
                )
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    static func words(_ progress: UpdateReport.Progress) -> String {
        switch progress.state {
        case .waiting where !progress.waitsFor.isEmpty: "Waiting for \(Reading.list(progress.waitsFor))."
        case .waiting, .downloading: "Downloading version \(progress.version)."
        default: "Installing version \(progress.version)."
        }
    }

    static func end(_ progress: UpdateReport.Progress, _ style: Style) -> String {
        switch progress.state {
        case .updated:
            let paused =
                progress.paused.isEmpty
                ? ""
                : style.dim(
                    " \(Reading.list(progress.paused)) \(progress.paused.count == 1 ? "resumes" : "resume") by \(progress.paused.count == 1 ? "itself" : "themselves")."
                )
            return style.good("Updated to version \(progress.version).") + paused
        case .undone:
            return style.warn(
                "Version \(progress.version) didn't start, so Bullpen went back to version \(progress.from) with the same queue."
            )
                + "\n  \(style.dim("Log".padded(14)))bullpen service log"
        case .calledOff: return "The update is cancelled, and nothing was changed."
        default:
            return style.warn("Version \(progress.version) wasn't installed.")
                + (progress.reason.map { " " + Reading.sentence($0) } ?? "")
        }
    }

    static func text(_ report: UpdateReport, _ style: Style) -> String {
        if let from = report.movedFrom {
            return style.warn("The Bullpen app isn't at \(from) any more.")
                + " Open it from its new location, and connect the service again in Settings."
        }
        if let app = report.appVersion, report.hasOlderApp {
            return style.warn("The app is version \(app), and the service is newer.")
                + " Replace the app with version \(report.version)."
        }
        if let app = report.appVersion {
            return style.warn("The app is version \(app), and the service is still \(report.version).")
                + " To bring them together:\n\n  bullpen service install"
        }
        guard let newest = report.newest else {
            if let problem = report.problem { return style.warn(Reading.sentence(problem)) }
            return report.lookedAt == nil || report.isBuiltFromSource
                ? "There is no newer version than \(report.version)."
                : style.good("Version \(report.version) is the newest.")
        }
        var lines = [
            style.warn("Version \(newest.version) is available.")
                + (report.isBuiltFromSource
                    ? style.dim(
                        " This copy was built from source. To update it, run this in its source folder:")
                    : style.dim(" You have \(report.version)."))
        ]
        // Without an answer from GitHub, this is what it said last.
        let known: [String] =
            report.problem.map {
                let day = report.lookedAt.map { " This is from \(Reading.day($0))." } ?? ""
                return ["", style.warn(Reading.sentence($0)) + day]
            } ?? []
        if report.isBuiltFromSource {
            lines += ["", "  \(sourceSteps[0])", "  \(sourceSteps[1])"] + known
            return lines.joined(separator: "\n")
        }
        if !newest.changes.isEmpty { lines += [""] + newest.changes.map { "  \($0)" } }
        lines += [
            "", "  \(style.dim("Install it".padded(14)))bullpen update --install",
            "  \(style.dim("Read more".padded(14)))\(newest.page)",
        ]
        if let blocked = report.blocked { lines += ["", blocked] }
        lines += known
        return lines.joined(separator: "\n")
    }
    static let sourceSteps = ["git pull && make install", "bullpen service install"]

    /// Installs a version. Its words go into the log of the service.
    private static func perform(_ text: String) async throws {
        guard let version = ReleaseVersion(text) else { throw ValidationError("\(text) isn't a version") }
        guard let own = Bundle.main.executableURL?.resolvingSymlinksInPath().path(percentEncoded: false),
            let release = InstalledRelease(with: own)
        else {
            throw ServiceAgent.Failure(description: "This copy was built from source, so it isn't replaced")
        }
        let work = Task { try await Updater(home: Service.home, release: release).update(to: version) }
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { work.cancel() }
            source.resume()
            return source
        }
        defer { for source in signals { source.cancel() } }
        let end = try await work.value
        Out.aside(
            "\(Date().formatted(.iso8601)) Update to version \(end.version): \(end.state.rawValue)"
                + (end.reason.map { ". \($0)" } ?? ""))
        guard end.state == .updated else { throw Ended(.failed) }
    }
}
