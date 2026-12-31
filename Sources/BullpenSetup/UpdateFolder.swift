import BullpenCore
import BullpenProtocol
import Foundation

/// What Bullpen knows about new versions, and how far an update is. It stands in files, because an update ends the service
/// and starts another one.
public struct UpdateFolder: Sendable {
    /// What GitHub said last. Only the service writes it.
    public struct Look: Codable, Sendable {
        /// When it was asked last, whether it answered or not.
        public var askedAt: Date?
        public var answeredAt: Date?
        public var problem: String?
        public var newest: UpdateReport.Release?
        public init() {}
    }

    public let home: BullpenHome
    private var folder: URL { home.updates }
    /// Every file this makes, and what the names of its folders begin with. Uninstalling knows them.
    public static let files = ["look.json", "progress.json", "lock", "decision"]
    public static let downloads = "download-"

    public init(home: BullpenHome) { self.home = home }

    private func read<Value: Decodable>(_ name: String) -> Value? {
        (try? Data(contentsOf: folder.appending(path: name))).flatMap {
            try? Wire.decoder.decode(Value.self, from: $0)
        }
    }
    private func write(_ value: some Encodable, _ name: String) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Wire.encode(value).write(to: folder.appending(path: name), options: .atomic)
    }

    public var look: Look { read("look.json") ?? Look() }
    public func keep(_ look: Look) throws { try write(look, "look.json") }

    /// Only whoever updates writes it, or the service once nobody does.
    public var progress: UpdateReport.Progress? { read("progress.json") }
    public func keep(_ progress: UpdateReport.Progress) throws { try write(progress, "progress.json") }

    /// Held for as long as somebody updates. macOS lets go of it when their program ends, however that happens.
    public final class Claim: Sendable {
        private let file: Int32
        fileprivate init?(_ path: String) {
            file = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard file >= 0 else { return nil }
            // Whoever only looks holds it for a moment, too.
            for _ in 0..<20 {
                if flock(file, LOCK_EX | LOCK_NB) == 0 { return }
                usleep(10_000)
            }
            close(file)
            return nil
        }
        deinit { close(file) }
    }
    private var lock: String { folder.appending(path: "lock").path(percentEncoded: false) }
    /// `nil` if somebody updates already.
    public func claim() -> Claim? {
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return Claim(lock)
    }
    public var isClaimed: Bool {
        let file = open(lock, O_RDONLY | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        return flock(file, LOCK_SH | LOCK_NB) != 0
    }

    /// Whether an update is called off or goes on is decided once, by whoever comes first. So nobody hears that it is
    /// called off while it installs.
    enum Decision: String {
        case callOff = "call off"
        case install
    }
    private var decision: String { folder.appending(path: "decision").path(percentEncoded: false) }
    /// Returns whether it was open until now.
    func decide(_ choice: Decision) -> Bool {
        let file = open(decision, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { return false }
        defer { close(file) }
        let text = Data(choice.rawValue.utf8)
        return text.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) } == text.count
    }
    private var decided: Decision? {
        (try? String(contentsOfFile: decision, encoding: .utf8)).flatMap(Decision.init)
    }
    var isCalledOff: Bool { decided == .callOff }
    public var isTooLate: Bool { decided == .install }
    /// Before the next update, and after each one.
    public func forgetDecision() { unlink(decision) }
    /// Whoever updates sees it within a moment, or right at its start if it hasn't begun yet. Returns `false` if it is too
    /// late, or can't be saved.
    public func callOff() -> Bool { isCalledOff || decide(.callOff) }

    /// A new folder for a download.
    func newDownload() throws -> URL {
        let new = folder.appending(path: Self.downloads + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return new
    }
    private func deleteDownloads() {
        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for name in names where name.hasPrefix(Self.downloads) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    /// Whether an update was ended between the app and the service, so that the app that fits still stands beside it.
    /// Without a record of it, or with yet another app in its place, somebody has to decide.
    public func isHalf(_ release: InstalledRelease, running: String) -> Bool {
        guard let progress, progress.version != running else { return false }
        return release.version?.description == progress.version && release.newVersion?.description == running
    }

    /// Finishes what an update left that was ended by force: the app that fits this service stays, and the other one goes.
    /// Called by the service, once it is certain that it stays itself.
    public func settle(_ release: InstalledRelease?, running: String = Bullpen.version, now: Date = Date()) {
        /// What there is to finish, and whether the app has to change its place back.
        func look() -> (progress: UpdateReport.Progress, isHalf: Bool)? {
            // What couldn't be finished before is tried again, such as when a drive is back.
            let isHalf = release.map { self.isHalf($0, running: running) } == true
            guard let progress = self.progress, progress.state.isUnderWay || isHalf,
                now.timeIntervalSince(progress.at) > 15 || now < progress.at
            else { return nil }
            return (progress, isHalf)
        }
        // Held until this is done, so that nobody begins in the middle. Whoever held it may have finished just now, so what
        // counts is how it looks from here on.
        guard look() != nil, let claim = claim() else { return }
        defer { withExtendedLifetime(claim) {} }
        guard let (last, isHalf) = look() else { return }
        var progress = last
        let wasInstalling = progress.state == .installing
        (progress.state, progress.reason) = (.failed, "The update was interrupted")
        if let release, isHalf || wasInstalling {
            do {
                if isHalf { try release.swap() }
                guard release.isThere else {
                    throw InstalledRelease.Failure(description: "The app isn't there")
                }
                progress.state = running == progress.version ? .updated : .undone
                if progress.state == .updated { progress.reason = nil }
            } catch {
                // The one that fits stays beside it until this works.
                progress.reason =
                    "The update was interrupted, and the app doesn't fit the service yet. \(error)"
                if progress != self.progress {
                    progress.waitsFor = []
                    try? keep(progress)
                }
                return
            }
        }
        release?.tidy()
        deleteDownloads()
        // Its program may only be slow to start. Nobody expects it any more, so it finds that it was called off.
        if progress.state == .failed { _ = decide(.callOff) } else { forgetDecision() }
        (progress.at, progress.waitsFor) = (now, [])
        try? keep(progress)
    }
}

extension UpdateFolder {
    /// Waits for some work, and ends it as soon as somebody calls the update off.
    fileprivate func unlessCalledOff<Value: Sendable>(_ work: Task<Value, any Error>) async throws -> Value {
        let watch = Task {
            while !isCalledOff { try await Task.sleep(for: .milliseconds(100)) }
            work.cancel()
        }
        defer { watch.cancel() }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }
}

/// Installs a release: the app, the command and the service, all of them or none.
public struct Updater: Sendable {
    let home: BullpenHome
    let release: InstalledRelease
    var feed = ReleaseFeed()
    var trust: InstalledRelease.Trust?
    var agent: ServiceAgent
    /// Replaces the service with another program, or leaves it as it is.
    var install: @Sendable (ServiceAgent, String, ServiceAgent.Claim) async throws -> Void = {
        try await $0.install(program: $1, under: $2)
    }

    public init(home: BullpenHome, release: InstalledRelease) {
        (self.home, self.release, trust) = (home, release, release.trust)
        agent = ServiceAgent(home: home)
    }

    /// Returns how it ended, which also stands in the files of `UpdateFolder`.
    ///
    /// Cancelling the task calls it off, until it begins to install.
    public func update(to version: ReleaseVersion) async throws -> UpdateReport.Progress {
        let folder = UpdateFolder(home: home)
        guard let claim = folder.claim() else {
            throw InstalledRelease.Failure(description: "An update is already in progress")
        }
        defer {
            folder.forgetDecision()
            withExtendedLifetime(claim) {}
        }
        let from = release.version?.description ?? Bullpen.version
        var progress = UpdateReport.Progress(.downloading, version.description, from: from, at: Date())
        func say(_ state: UpdateReport.Progress.State, _ reason: String? = nil) throws {
            (progress.state, progress.reason, progress.at) = (state, reason, Date())
            if state != .waiting { progress.waitsFor = [] }
            try folder.keep(progress)
        }
        try say(.downloading)
        let installing: ServiceAgent.Claim
        do {
            // Before anything else is asked of the Mac.
            installing = try agent.claimToInstall()
            if let obstacle = release.obstacle { throw InstalledRelease.Failure(description: obstacle) }
            // Somebody may have called it off before this program was there to hear it.
            let preparing = Task { try await prepare(version, in: folder) }
            try await folder.unlessCalledOff(preparing)
            do {
                try say(.waiting)
                if agent.isLoaded {
                    let (from, to) = (from, version.description)
                    let home = home
                    let waiting = Task { () -> [String] in
                        var paused: Set<String> = []
                        try await Room(home: home).wait { jobs in
                            paused.formUnion(jobs.filter(Reading.hasFramesLeft).map(\.name))
                            try? folder.keep(
                                .init(
                                    .waiting, to, from: from, at: Date(), waitsFor: jobs.map(Reading.waits),
                                    paused: paused.sorted()))
                        }
                        return paused.sorted()
                    }
                    progress.paused = try await folder.unlessCalledOff(waiting)
                }
                guard folder.decide(.install) else {
                    if folder.isCalledOff { throw CancellationError() }
                    throw InstalledRelease.Failure(
                        description: "Nothing can be saved in Bullpen's folder, so nothing was installed")
                }
                try Task.checkCancellation()
            } catch {
                await Room(home: home).leave()
                throw error
            }
            try say(.installing)
        } catch {
            release.tidy()
            try say(
                error is CancellationError ? .calledOff : .failed,
                error is CancellationError ? nil : Self.words(error))
            return progress
        }
        // From here on it goes to its end, whoever wants to stop it, because half an update is worse than either version.
        let (release, agent, install) = (release, agent, install)
        let problem = await Task { () -> (words: String, isUndone: Bool)? in
            do {
                try release.swap()
                do {
                    try await install(agent, release.service.path(percentEncoded: false), installing)
                } catch {
                    try release.swap()
                    throw error
                }
                return nil
            } catch { return (Self.words(error), (error as? ServiceAgent.Failure)?.isUndone == true) }
        }.value
        // If even the way back failed, such as in a locked app, the one that fits waits beside it. See `settle`.
        if problem == nil || release.version?.description == from { release.tidy() }
        try say(problem.map { $0.isUndone ? .undone : .failed } ?? .updated, problem?.words)
        return progress
    }

    /// Puts the new version beside the installed one, once it is certain that it is genuine.
    private func prepare(_ version: ReleaseVersion, in folder: UpdateFolder) async throws {
        guard let found = try await feed.release(version), found.version == version else {
            throw InstalledRelease.Failure(description: "Version \(version) isn't there any more")
        }
        let place = try folder.newDownload()
        defer { try? FileManager.default.removeItem(at: place) }
        let free = (try? place.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity
        // The download, what is in it, and a second copy of that beside the app.
        guard free.map({ Int64($0) > 8 * found.bytes + 100_000_000 }) ?? true else {
            throw InstalledRelease.Failure(description: "There isn't enough disk space for the update")
        }
        let archive = place.appending(path: "download.zip")
        try await feed.fetch(found, archive) { _ in }
        try Task.checkCancellation()
        let unpacked = place.appending(path: "unpacked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
        // It stays inside this folder, whatever names are in the archive.
        try Self.run(
            "/usr/bin/tar", "-xf", archive.path(percentEncoded: false), "-C",
            unpacked.path(percentEncoded: false))
        try Task.checkCancellation()
        release.tidy()
        try FileManager.default.copyItem(
            at: unpacked.appending(path: "Bullpen.app", directoryHint: .isDirectory), to: release.new)
        // Where it is now, because this is the copy that gets installed.
        try release.check(InstalledRelease(app: release.new), is: version, trusting: trust)
        InstalledRelease(app: release.new).flush()
    }

    private static func run(_ program: String, _ arguments: String...) throws {
        let process = Process()
        (process.executableURL, process.arguments) = (URL(filePath: program), arguments)
        (process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw InstalledRelease.Failure(
                description: "The download can't be unpacked, so nothing was installed")
        }
    }

    private static func words(_ error: any Error) -> String {
        switch error {
        case let failure as InstalledRelease.Failure: failure.description
        case let failure as ReleaseFeed.Failure: failure.description
        case let failure as ServiceAgent.Failure: failure.description
        default: error.localizedDescription
        }
    }
}

/// Keeps the queue from starting anything new, for as long as somebody waits for an update.
public struct Room: Sendable {
    let home: BullpenHome
    public init(home: BullpenHome) { self.home = home }

    /// Returns when nothing is cut off any more. If this program ends before, the queue goes on by itself.
    ///
    /// - Parameter change: Hears what still has to end, every time that changes.
    public func wait(_ change: ([JobReport]) -> Void) async throws {
        var last: [JobID]?
        while true {
            let answer = await Self.within(.seconds(30)) { () -> [JobReport]? in
                do { return try await Client(path: home.socket).ask(UpdateAsk()).waitsFor } catch Client
                    .Unreachable
                    .notRunning
                {
                    // It crashed, and what it started goes on without it.
                    return []
                } catch { return nil }
            }
            try Task.checkCancellation()
            guard let left = answer ?? nil else {
                throw ServiceAgent.Failure(
                    description: "The service didn't say what's running, so nothing was installed")
            }
            if last != left.map(\.job) { change(left) }
            guard !left.isEmpty else { return }
            last = left.map(\.job)
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// Lets the queue go on right away.
    public func leave() async {
        _ = await Self.within(.seconds(5)) {
            try await Client(path: home.socket).ask(UpdateAsk(isCalledOff: true))
        }
    }

    /// Nil if it fails or takes longer. A service that hangs may never answer.
    public static func within<Answer: Sendable>(
        _ limit: Duration, _ work: @escaping @Sendable () async throws -> Answer
    ) async -> Answer? {
        let (answers, answer) = AsyncStream<Answer?>.makeStream()
        Task { answer.yield(try? await work()) }
        Task {
            try? await Task.sleep(for: limit)
            answer.yield(nil)
        }
        return await answers.first { _ in true } ?? nil
    }
}
