import BullpenCore
import BullpenFrames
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
        let place = URL(filePath: folder, directoryHint: .isDirectory)
        // Without the drive there is nothing to look at anyway.
        let kept = await DriveWork.shared.run(in: place, patience: .seconds(5), wait: .init()) {
            try ReplacedFrames.all(in: place).filter { $0.files.contains(file) }.map {
                VersionsAsk.Version(
                    file: ReplacedFrames.folder(of: $0, in: place).appending(path: file).path(
                        percentEncoded: false),
                    at: $0.date)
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
            found.append(.init(file: path, at: same.at, job: other.id, name: other.request.name))
        }
        return Array(found.sorted { $0.at > $1.at }.prefix(Self.most))
    }

    /// The same scene, or a job with the same name. The first file of a scene is the scene itself.
    static func isSameShot(_ one: JobRecord, _ other: JobRecord) -> Bool {
        if let scene = one.findings.scene?.files.first, scene == other.findings.scene?.files.first {
            return true
        }
        return one.request.name == other.request.name
    }
}
