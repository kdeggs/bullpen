import BullpenFrames
import BullpenMac
import BullpenProtocol
import Foundation

/// Takes away what the service keeps on this Mac. The service must have ended.
///
/// Rendered frames belong to the owner and stay, and so do frames that were replaced. Only files that Bullpen itself
/// makes are deleted, because `BULLPEN_HOME` can name a folder with other files in it.
public enum Removal {
    /// - Parameter givingUp: Whether jobs that haven't ended may go too. Their programs are ended first.
    public static func run(
        _ home: BullpenHome, givingUp: Bool, patience: Duration = .seconds(10)
    ) async throws -> RemovalReport {
        var report = RemovalReport()
        if exists(home.folder.appending(path: "bullpen.sqlite")) {
            do {
                // Nobody else can open the queue while this one is here.
                let store = try Store(folder: home.folder)
                report.unfinished = try store.queue().count
                if report.unfinished > 0, !givingUp { return report }
                // A script in a turn belongs to whoever started it.
                for job in try store.withPrograms() where !job.request.isTurn {
                    if let program = job.findings.program {
                        await LeftOverProgram.stop(program, patience: patience)
                    }
                }
                try tidyOutput(of: store, &report)
            } catch {
                // A queue that can't be read is no reason to stay. One that another service uses is.
                guard givingUp, !(error is Store.InUse) else { throw error }
            }
        }
        try deleteFiles(home)
        report.hasOtherFiles = exists(home.folder)
        return report
    }

    private static func tidyOutput(of store: Store, _ report: inout RemovalReport) throws {
        let folders = Set(try store.everyJob().compactMap { $0.request.folder ?? $0.findings.folder })
        for path in folders.sorted() {
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            guard exists(folder) else {
                if isOnMissingDrive(folder) { report.foldersNotReached.append(path) }
                continue
            }
            do {
                let isGone = try FramePlacer(output: folder).removeHiddenFolder {
                    $0.hasPrefix("\(store.id)-job")
                }
                if !isGone { report.foldersWithFrames.append(path) }
            } catch {
                report.foldersNotReached.append(path)
            }
        }
    }

    private static func isOnMissingDrive(_ folder: URL) -> Bool {
        let parts = folder.pathComponents
        return parts.count > 2 && parts[1] == "Volumes" && !exists(URL(filePath: "/Volumes/\(parts[2])"))
    }

    private static func deleteFiles(_ home: BullpenHome) throws {
        let folder = home.folder
        for name in ["bullpend.sock", "service.log", "lock", "bullpen.sqlite-shm", "bullpen.sqlite-wal"] {
            try delete(folder.appending(path: name))
        }
        try clear(home.logs) { $0.wholeMatch(of: /job-\d+\.log/) != nil }
        try clear(folder.appending(path: "programs")) { $0 == "blender-driver.py" }
        try clear(home.feedback) { $0.wholeMatch(of: /\d+\.json/) != nil }
        // Last, so that a removal that was interrupted can be asked for again.
        try delete(folder.appending(path: "bullpen.sqlite"))
        try clear(folder) { _ in false }
    }

    /// Deletes the files that are Bullpen's own, and the folder if nothing else is in it.
    private static func clear(_ folder: URL, _ isOwn: (String) -> Bool) throws {
        guard exists(folder) else { return }
        var others: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            if isOwn(name) { try delete(folder.appending(path: name)) } else { others.append(name) }
        }
        guard others.allSatisfy({ $0 == ".DS_Store" }) else { return }
        try delete(folder)
    }

    private static func delete(_ url: URL) throws {
        if exists(url) { try FileManager.default.removeItem(at: url) }
    }
    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }
}
