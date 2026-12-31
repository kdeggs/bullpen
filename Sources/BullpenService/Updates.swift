import BullpenPrograms
import BullpenProtocol
import BullpenSetup
import Foundation

/// Looks for new versions of Bullpen, and starts the program that installs one.
///
/// That program is Bullpen's own command and not this service, because an update ends the service.
public actor Updates {
    private let folder: UpdateFolder
    private let feed: ReleaseFeed
    private let release: InstalledRelease?
    /// The version of this service.
    public nonisolated let running: String
    private let clock: @Sendable () -> Date
    private let start: @Sendable (InstalledRelease, String) async throws -> Void
    /// Reads every file of the app, so it is asked once for each app that stands there.
    private var isSigned: Bool {
        guard let release, release.isThere else { return false }
        let version = release.version
        if let signed, signed == version { return true }
        // Asked again if it isn't, because somebody may just be copying it there.
        guard unsignedAt.map({ !(0..<30 ~= clock().timeIntervalSince($0)) }) ?? true else { return false }
        guard release.isSigned else {
            unsignedAt = clock()
            return false
        }
        (signed, unsignedAt) = (version, nil)
        return true
    }
    /// The version that was signed when it was asked last.
    private var signed: ReleaseVersion??
    /// When it wasn't.
    private var unsignedAt: Date?
    /// When GitHub was asked last, even if that can't be kept in a file.
    private var askedAt: Date?
    private var movedFrom: String? {
        release.flatMap { $0.isThere ? nil : $0.app.path(percentEncoded: false) }
    }
    /// Somebody may also have replaced it by hand. While an update is on its way, the two differ for a moment.
    private var appVersion: String? {
        guard let release, let version = release.version, version.description != running, !folder.isClaimed,
            folder.progress?.state.isUnderWay != true, !folder.isHalf(release, running: running)
        else { return nil }
        return version.description
    }

    /// - Parameters:
    ///   - origin: Where this service was installed from.
    ///   - start: Runs the command that installs a version, and doesn't wait for its end.
    init(
        home: BullpenHome, origin: String?, feed: ReleaseFeed = ReleaseFeed(),
        running: String = Bullpen.version,
        clock: @escaping @Sendable () -> Date = { Date() },
        start: @escaping @Sendable (InstalledRelease, String) async throws -> Void
    ) {
        folder = UpdateFolder(home: home)
        release = origin.flatMap(InstalledRelease.init)
        (self.feed, self.running, self.clock, self.start) = (feed, running, clock, start)
    }

    public init(home: BullpenHome, environment: [String: String]) {
        self.init(
            home: home, origin: environment[ServiceAgent.originKey],
            running: Rehearsal.version ?? Bullpen.version
        ) { release, version in
            let own = environment.filter {
                ["HOME", "USER", "LOGNAME", "TMPDIR", "PATH", "LANG", "BULLPEN_HOME"].contains($0.key)
                    || $0.key.hasPrefix("BULLPEN_TEST_")
            }
            let setup = ChildProcess.Setup(
                command: [release.command.path(percentEncoded: false), "update", "--perform", version],
                directory: "/", environment: own, log: home.serviceLog)
            _ = try await ChildProcess.launch(setup, wait: .init()) { _ in }
        }
    }

    // MARK: Looking

    /// Once a day at most. A question that never reached GitHub is asked again after an hour.
    public func lookIfDue() async {
        let last = [folder.look.askedAt, askedAt].compactMap(\.self).max()
        // A clock that was wrong for a while must not keep it from looking for years.
        guard last.map({ !(0..<86_400 ~= clock().timeIntervalSince($0)) }) ?? true else { return }
        await look(isDaily: true)
    }

    func look(isDaily: Bool = false) async {
        var look = folder.look
        look.askedAt = clock()
        do {
            let found = try await feed.newest()
            look.newest = found.map {
                .init(version: $0.version.description, changes: $0.changes, page: $0.page)
            }
            (look.answeredAt, look.problem) = (clock(), nil)
        } catch {
            let failure = error as? ReleaseFeed.Failure
            look.problem = failure?.description ?? error.localizedDescription
            if isDaily, failure?.wasOffline != false {
                look.askedAt = clock().addingTimeInterval(3600 - 86_400)
            }
        }
        askedAt = look.askedAt
        try? folder.keep(look)
    }

    func report(looksDaily: Bool) -> UpdateReport {
        let look = folder.look
        let mine = ReleaseVersion(running)
        let newest = look.newest.flatMap { one in
            ReleaseVersion(one.version).flatMap { new in mine.map { new > $0 } ?? true ? one : nil }
        }
        return UpdateReport(
            version: running, isBuiltFromSource: !isSigned && movedFrom == nil, looksDaily: looksDaily,
            lookedAt: look.answeredAt,
            problem: look.problem, newest: newest, progress: folder.progress,
            blocked: isSigned && movedFrom == nil && newest != nil ? release?.obstacle : nil,
            movedFrom: movedFrom, appVersion: appVersion)
    }

    // MARK: Installing

    /// Whether this version can be installed here, before anybody is asked for it.
    func check(_ version: String) async throws {
        if let movedFrom {
            throw Problem(
                .notPossibleNow,
                "The Bullpen app isn't at \(movedFrom) any more. Open it from its new location to connect it again"
            )
        }
        if let appVersion {
            throw Problem(
                .notPossibleNow,
                report(looksDaily: false).hasOlderApp
                    ? "The app is version \(appVersion), and the service is newer. Download version \(running) of the app first"
                    : "The app is version \(appVersion) already. To bring the service to the same version:  bullpen service install"
            )
        }
        guard isSigned, let release else {
            throw Problem(
                .notPossibleNow,
                "This copy was built from source, so Bullpen doesn't replace it. To update it:  git pull && make install && bullpen service install"
            )
        }
        if folder.isClaimed || folder.progress?.state.isUnderWay == true {
            throw Problem(.notPossibleNow, "An update is already in progress")
        }
        guard !folder.isHalf(release, running: running) else {
            throw Problem(
                .notPossibleNow,
                "The last update was interrupted, and the app can't be restored yet. Make sure that it isn't locked"
            )
        }
        guard let newest = report(looksDaily: false).newest else {
            throw Problem(.notPossibleNow, "Version \(running) is the newest that Bullpen knows of")
        }
        guard newest.version == version else {
            throw Problem(.notPossibleNow, "The newest version is \(newest.version), and not \(version)")
        }
        if let obstacle = release.obstacle { throw Problem(.notPossibleNow, obstacle) }
    }

    func install(_ version: String) async throws {
        try await check(version)
        guard let release else { return }
        folder.forgetDecision()
        // Before the program runs, so that everybody sees that somebody is at it.
        try folder.keep(.init(.downloading, version, from: running, at: clock()))
        do { try await start(release, version) } catch {
            let why = (error as? ChildProcess.LaunchFailure)?.sentence ?? error.localizedDescription
            try? folder.keep(.init(.failed, version, from: running, at: clock(), reason: why))
            throw Problem(.notPossibleNow, "The update couldn't start. \(why)")
        }
    }

    func callOff() throws {
        guard let state = folder.progress?.state, state.isUnderWay else {
            throw Problem(.notPossibleNow, "There is no update to cancel")
        }
        guard state != .installing else {
            throw Problem(.notPossibleNow, "The new version is being installed, so it is too late to cancel")
        }
        guard folder.callOff() else {
            throw Problem(
                .notPossibleNow,
                folder.isTooLate
                    ? "The new version is being installed, so it is too late to cancel"
                    : "Nothing can be saved in Bullpen's folder, so the update can't be cancelled")
        }
    }

    /// Whether somebody could install this version now.
    public func offers(_ version: String) -> Bool { report(looksDaily: false).newest?.version == version }

    /// Finishes what an update left that was cut short. Only once it is certain that this service stays.
    public func settle() { folder.settle(release, running: running, now: clock()) }
}
