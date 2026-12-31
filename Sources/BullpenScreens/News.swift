import BullpenCore
import BullpenProtocol
import Foundation

/// Something that happened in the queue and that the owner may want to hear about while they do something else.
public struct News: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case finished
        /// Approvals, failed jobs, and jobs that stand still until somebody does something.
        case needsYou = "needs_you"
        /// Test frames are ready to look at.
        case firstFrames = "first_frames"
    }
    public var kind: Kind
    public var title: String
    public var text: String
    public var job: JobID
    /// The request somebody can answer right there.
    public var request: ChangeRequest?

    /// Identifies it, so that the same thing is said once.
    public var id: String { request.map { "request-\($0.id)" } ?? "\(kind.rawValue)-\(job)" }

    /// What is new from one look at the queue to the next. Nothing at the first look, because all of it is old then.
    static func between(_ last: (status: StatusAsk.Answer, at: Date)?, _ new: StatusAsk.Answer) -> [News] {
        guard let (old, at) = last else { return [] }
        let before = Dictionary(
            (old.rendering + old.line + old.ended).map { ($0.job, $0) },
            uniquingKeysWith: { first, _ in first })
        var news: [News] = []
        for job in new.rendering + new.line + new.ended {
            let last = before[job.job]
            // One that wasn't there is new, or it is an old one that comes back into the list of the last few.
            // Dates come in whole seconds.
            guard last != nil || job.addedAt.timeIntervalSince1970 >= at.timeIntervalSince1970.rounded(.down)
            else { continue }
            func add(_ kind: Kind, _ title: String, _ text: String?) {
                news.append(.init(kind: kind, title: title, text: text ?? "", job: job.job))
            }
            switch job.state {
            case .finished where last?.hasEnded != true:
                add(.finished, "\(job.name) is completed", job.framesTotal.map { Words.count($0, "frame") })
            case .failed where last?.hasEnded != true: add(.needsYou, "\(job.name) failed", job.reason)
            case .needsApproval where last?.state != .needsApproval:
                add(
                    .firstFrames, "\(job.name) is ready to review",
                    job.framesDone.map {
                        "\(Words.count($0, "test frame")). The rest waits for your approval"
                    })
            case .paused, .waiting:
                // Somebody who pauses a job knows that they did. A reason means that something else did.
                if job.needsAnswer == true, last?.needsAnswer != true, let reason = job.reason {
                    add(
                        .needsYou, "\(job.name) needs attention", Wording.filesInTheWay(job) ?? reason)
                }
            default: break
            }
        }
        let known = Set((old.requests ?? []).map(\.id))
        for request in new.requests ?? [] where !known.contains(request.id) {
            news.append(
                .init(
                    kind: .needsYou, title: Reading.question(request),
                    text: request.why ?? Wording.asker(request), job: request.job,
                    request: request))
        }
        return news
    }
}
