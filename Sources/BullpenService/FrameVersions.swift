import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation

/// Finds other versions of a frame.
struct FrameVersions: Sendable {
    let store: Store
    private static let most = 20

    func list(_ job: JobRecord, _ number: Int) async throws -> [VersionsAsk.Version] {
        guard
            let frame = try store.frames(of: job.id).first(where: { $0.frame == number && $0.state == .done }
            ),
            let file = Engine.main(frame.files), let folder = job.findings.folder ?? job.request.folder
        else { return [] }
        let replaced = try store.replaced().filter { $0.frame == number }
        let place = URL(filePath: folder, directoryHint: .isDirectory)
        // Without the drive there is nothing to look at anyway.
        let kept = await DriveWork.shared.run(in: place, patience: .seconds(5), wait: .init()) {
            try ReplacedFrames.all(in: place).filter { $0.files.contains(file) }.map { kept in
                // An earlier job may have rendered it.
                let known = replaced.first { $0.isAbout(kept) }
                let owner = try known.flatMap { try store.job($0.job) } ?? job
                return VersionsAsk.Version(
                    file: ReplacedFrames.folder(of: kept, in: place).appending(path: file).path(
                        percentEncoded: false),
                    at: kept.date, look: owner.look(of: known?.scene))
            }
        }
        var found = (try? kept?.get()) ?? []
        for other in try store.everyJob().reversed() where other.id != job.id && Self.isSameShot(other, job) {
            guard found.count < 2 * Self.most, let its = other.findings.folder ?? other.request.folder,
                let same = try store.finished(FrameSet([number]), of: other.id, limit: 1).first,
                let name = Engine.main(same.files)
            else { continue }
            let path = (its as NSString).appendingPathComponent(name)
            // In the same folder, the file is the one that is on screen already.
            guard path != (folder as NSString).appendingPathComponent(file) else { continue }
            found.append(
                .init(
                    file: path, at: same.at, job: other.id, look: other.look(of: same.scene),
                    name: other.request.name))
        }
        return Array(found.sorted { $0.at > $1.at }.prefix(Self.most))
    }

    /// The same scene, or a job with the same name.
    static func isSameShot(_ one: JobRecord, _ other: JobRecord) -> Bool {
        let isSameName = one.request.name == other.request.name
        guard let scene = scene(of: one), let its = self.scene(of: other) else { return isSameName }
        if scene == its { return true }
        // A job without a name is called like its file, and many shots have a "scene.blend".
        let usual = ((scene as NSString).lastPathComponent as NSString).deletingPathExtension
        return isSameName && one.request.name != usual
    }
    /// The first file of the scene that the command names. The others, such as a sky, can be part of many scenes.
    private static func scene(of job: JobRecord) -> String? {
        let files = Set(job.findings.scene?.files ?? [])
        return job.request.command.dropFirst().lazy.map { word in
            JobOptions.whole(word, in: job.request.directory)
        }.first { files.contains($0) }
    }
}
