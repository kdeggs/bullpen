import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation

extension Store {
    /// Writes down what became of the files of a job before it started. Only until it has really started, because a job
    /// that is resumed isn't compared with the day it was added.
    ///
    /// - Parameter isTrial: It starts for one trial frame, and may then wait for hours. What is found now stays, and the
    ///   files are looked at again later.
    func keep(_ found: Inputs.Found, of id: JobID, isTrial: Bool = false, at now: Date) throws {
        var news: [FileChange]?
        let job = try change(id) {
            guard $0.looksAtInputs, let inputs = $0.request.inputs else { return }
            let before = $0.findings.filesChanged ?? []
            let known = Set(inputs.map(\.file))
            let new = found.changed.filter { known.contains($0.file) && !before.contains($0) }
            $0.findings.filesChanged =
                before.filter { old in !new.contains { $0.file == old.file } } + new
            $0.findings.hadOnlyTrial = isTrial ? true : nil
            news = new
        }
        guard let news, let job else { return }
        for line in Reading.changes(news, since: job.addedAt) { note(.changed, line, for: id, at: now) }
        if let unknown = Reading.unknown(found.unknown),
            try !events(of: id).contains(where: { $0.text == unknown })
        {
            note(.changed, unknown, for: id, at: now)
        }
    }
}

extension JobRecord {
    /// Whether its files are still to be compared with those that were submitted.
    var looksAtInputs: Bool { findings.filesChanged == nil || findings.hadOnlyTrial == true }
}
