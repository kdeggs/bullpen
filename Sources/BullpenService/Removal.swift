import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import BullpenSetup
import Foundation

/// Takes away what the service keeps on this Mac. The service must have ended.
///
/// Rendered frames belong to the owner and stay, and so do frames that were replaced or never got into place. Only files
/// that Bullpen itself makes are deleted, because `BULLPEN_HOME` can name a folder with other files in it.
public enum Removal {
    public static func run(
        _ home: BullpenHome, _ ask: RemovalAsk, patience: Duration = .seconds(10),
        queuePatience: Duration = .seconds(5)
    ) async throws -> RemovalReport {
        var report = RemovalReport()
        do { report.hasQueue = try isThere(home.folder.appending(path: "bullpen.sqlite")) } catch {
            // What nobody may look into can't be deleted either.
            report.problem = Problem(.notPossibleNow, "\(error). Nothing was removed")
            return report
        }
        do {
            if !report.hasQueue, ask.expectsQueue {
                throw Database.Failure(message: "The queue isn't in \(home.path)")
            }
            let jobs = report.hasQueue ? try Store.look(in: home.folder) : []
            report.problem = refusal(of: jobs, ask)
            report.scripts = jobs.filter { $0.request.isTurn && (!$0.state.hasEnded || isRunning($0)) }
                .map { .init(job: $0.id, name: $0.request.name, isRunning: isRunning($0)) }
        } catch {
            report.isQueueUnreadable = true
            report.problem = refusal(unreadable: error, ask)
        }
        if ask.onlyLooks || report.problem != nil { return report }

        guard report.hasQueue || report.isQueueUnreadable else {
            // Without a queue or a service, only the usual folder is surely Bullpen's own.
            if home.isUsual || ask.hadService == true || Versions(home: home).isThere {
                try deleteFiles(home)
            }
            report.hasOtherFiles = exists(home.folder)
            return report
        }
        do {
            // Nobody else can open the queue while this one is here.
            guard report.hasQueue else { throw Database.Failure(message: "There is no queue") }
            let store = try Store(folder: home.folder, patience: queuePatience)
            // A script in a turn belongs to whoever started it.
            for job in try store.withPrograms() where !job.request.isTurn {
                if let program = job.findings.program {
                    await LeftOverProgram.stop(program, patience: patience)
                }
            }
            try tidyOutput(of: store, &report)
        } catch let inUse as Store.InUse {
            throw inUse
        } catch {
            guard report.isQueueUnreadable else { throw error }
        }
        try deleteFiles(home)
        report.hasOtherFiles = exists(home.folder)
        return report
    }

    // MARK: Whether it may

    private static func refusal(of jobs: [JobRecord], _ ask: RemovalAsk) -> Problem? {
        let left = jobs.filter { !$0.state.hasEnded }
        guard !left.isEmpty else { return nil }
        guard ask.givesUpJobs else {
            return Problem(
                .notPossibleNow,
                "\(Words.count(left.count, "job")) \(left.count == 1 ? "hasn't" : "haven't") ended, so nothing was "
                    + "removed.\nTo cancel \(left.count == 1 ? "it" : "them") and uninstall:  "
                    + "bullpen uninstall --cancel-jobs")
        }
        return left.first { !ask.sender.owns($0.request.sender) }.map {
            Problem(
                .needsApproval,
                "Job \($0.id) belongs to \($0.request.sender.name). Only they or the owner of this Mac can cancel it"
            )
        }
    }

    private static func refusal(unreadable error: any Error, _ ask: RemovalAsk) -> Problem? {
        guard ask.givesUpJobs else {
            return Problem(
                .notPossibleNow,
                "\(error). There may be jobs that haven't ended, so nothing was removed.\n"
                    + "To uninstall anyway:  bullpen uninstall --cancel-jobs")
        }
        guard ask.sender.isPerson != true else { return nil }
        return Problem(
            .needsApproval, "The queue can't be read, so only the owner of this Mac can remove it")
    }

    private static func isRunning(_ job: JobRecord) -> Bool {
        guard let program = job.findings.program else { return false }
        return ProcessTable.identity(of: program.pid) == program
    }

    // MARK: Output folders

    private static func tidyOutput(of store: Store, _ report: inout RemovalReport) throws {
        var folders: Set<String> = []
        // Read back in full, but something was in the way when they should have moved into place.
        var unplaced: Set<String> = []
        for job in try store.everyJob() where job.startedAt != nil {
            folders.formUnion(
                [job.request.folder, job.findings.folder].compactMap(\.self)
                    + (job.findings.earlierFolders ?? []))
            for frame in try store.frames(of: job.id) where frame.state == .placing {
                unplaced.insert(JobRun.stagingName(store, job.id, frame.frame))
            }
        }
        for path in folders.sorted() {
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            guard exists(folder) else {
                report.foldersNotReached.append(path)
                continue
            }
            do {
                let isGone = try FramePlacer(output: folder).removeHiddenFolder {
                    $0.hasPrefix("\(store.id)-job") && !unplaced.contains($0)
                }
                if !isGone { report.foldersWithFrames.append(path) }
            } catch {
                report.foldersNotReached.append(path)
            }
        }
    }

    // MARK: Files

    private static func deleteFiles(_ home: BullpenHome) throws {
        let folder = home.folder
        // Nothing can be deleted in a folder that nobody may look into.
        _ = try isThere(folder.appending(path: "bullpen.sqlite"))
        for name in ["bullpend.sock", "service.log", "service.plist", "lock", AgentGuide.recordName] {
            try delete(folder.appending(path: name))
        }
        try delete(home.wholeFiles)
        try clear(home.logs) { $0.wholeMatch(of: /job-\d+\.log/) != nil }
        try clear(folder.appending(path: "programs")) { $0.hasPrefix("blender-driver.py") }
        try deletePlugins(home.plugins)
        try deleteUpdates(home.updates)
        try clear(home.looks) { $0.wholeMatch(of: /[\da-z_.\-]+\.png/) != nil }
        try deleteImages(home.images)
        try clear(home.feedback) { $0.wholeMatch(of: /\d+\.json/) != nil }
        // The service may run from here, so that it can come back if anything before this fails.
        for name in Versions.folders {
            try clear(home.versions.appending(path: name)) { Versions.files.contains($0) }
        }
        try clear(home.versions) { _ in false }
        // Last, so that a removal that was interrupted can be asked for again.
        for name in Versions.queueFiles.reversed() {
            try delete(folder.appending(path: name + ".new"))
            try delete(folder.appending(path: name))
        }
        try clear(folder) { _ in false }
    }

    /// Deletes the files that are Bullpen's own, and the folder if nothing else is in it.
    private static func clear(_ folder: URL, _ isOwn: (String) -> Bool) throws {
        guard
            let names = try? FileManager.default.contentsOfDirectory(
                atPath: folder.path(percentEncoded: false))
        else { return }
        for name in names where isOwn(name) { try delete(folder.appending(path: name)) }
        if names.allSatisfy({ isOwn($0) || $0 == ".DS_Store" }) {
            try delete(folder.appending(path: ".DS_Store"))
        }
        // Does nothing if something is left in it.
        rmdir(folder.path(percentEncoded: false))
    }

    /// Leaves the folder alone if it is a link, or something else.
    private static func deleteImages(_ url: URL) throws {
        guard let folder = try? ImageFolder(url) else { return }
        do { for name in try folder.names() { try folder.delete(name) } } catch {
            throw Database.Failure(message: "The copies of images can't be deleted: \(error)")
        }
        try clear(url) { _ in false }
    }

    /// A download that was cut short is a folder of its own.
    private static func deleteUpdates(_ folder: URL) throws {
        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for name in names where name.hasPrefix(UpdateFolder.downloads) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
        try clear(folder) { UpdateFolder.files.contains($0) }
    }

    /// Everything with a `plugin.json` is a copy that Bullpen made. Other folders there are somebody else's.
    private static func deletePlugins(_ folder: URL) throws {
        var info = stat()
        guard lstat(folder.path(percentEncoded: false), &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            return
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            let one = folder.appending(path: name)
            guard lstat(one.path(percentEncoded: false), &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                PluginStore.isPassing(name) || exists(one.appending(path: Plugin.fileName))
            else { continue }
            do { try FileManager.default.removeItem(at: one) } catch {
                throw Database.Failure(
                    message: "The plug-in \(name) can't be deleted: \(error.localizedDescription)")
            }
        }
        try clear(folder) { _ in false }
    }

    /// Only a file. A folder with the same name is somebody else's.
    private static func delete(_ url: URL) throws {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR, unlink(path) != 0, errno != ENOENT
        else { return }
        throw Database.Failure(
            message: "\(url.lastPathComponent) can't be deleted: \(String(cString: strerror(errno)))")
    }

    /// Not being allowed to look isn't the same as nothing being there.
    private static func isThere(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path(percentEncoded: false), &info) == 0 { return true }
        guard [ENOENT, ENOTDIR].contains(errno) else {
            throw Database.Failure(message: "The queue can't be opened: \(String(cString: strerror(errno)))")
        }
        return false
    }

    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }
}
