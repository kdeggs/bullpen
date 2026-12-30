import BullpenCore
import BullpenProtocol
import Foundation

/// What somebody wants to do with a job that isn't theirs waits here until the owner of the Mac decides.
///
/// This prevents mistakes between agents of one person. It isn't a security barrier.
struct Requests: Sendable {
    let engine: Engine
    let store: Store

    /// Enough for anybody who means it.
    private static let mostOpen = 20
    private static let mostAnswered = 20

    /// Keeps a request and refuses with its number. Asking for the same thing again changes nothing but the reason.
    func ask(
        _ kind: ChangeRequest.Kind, _ job: JobRecord, to placement: Placement? = nil, ahead: JobRecord? = nil,
        frames: FrameSet? = nil, by sender: Sender, why: String?
    ) throws -> Problem {
        try check(kind, job.id, to: placement, frames: frames, by: sender, why: why)
        let request = try keep(kind, job, to: placement, ahead: ahead, frames: frames, by: sender, why: why)
        // Going ahead of somebody is what needs the owner only if the job is the sender's own.
        let whose = sender.owns(job.request.sender) ? ahead ?? job : job
        return Problem(
            .needsApproval,
            "\(whose.request.name) belongs to \(whose.request.sender.name), so the owner of this Mac decides. "
                + "Request \(request.id) waits for approval", request: request.id)
    }

    /// The same for a new version of Bullpen.
    func ask(update version: String, by sender: Sender, why: String?) throws -> Problem {
        try check(.update, nil, by: sender, why: why)
        let why = why.flatMap { $0.isEmpty ? nil : $0 }
        let same = try open(by: sender).first { $0.kind == .update && $0.version == version }
        if let same, let why { try store.change(request: same.id, why: why) }
        let request =
            try same
            ?? store.add(
                .init(kind: .update, job: .noJob, version: version, sender: sender, why: why, at: Date()))
        return Problem(
            .needsApproval,
            "Only the owner of this Mac can install an update. Request \(request.id) waits for approval",
            request: request.id)
    }

    /// Whether a request would be kept. Asked before anything else happens, so that a refusal changes nothing.
    func check(
        _ kind: ChangeRequest.Kind, _ job: JobID?, to placement: Placement? = nil,
        frames: FrameSet? = nil, by sender: Sender, why: String?
    ) throws {
        guard why?.count ?? 0 <= 1000 else {
            throw Problem(.badRequest, "A reason can have up to 1,000 characters")
        }
        let open = try open(by: sender)
        if let job, Self.same(kind, job, placement, frames, in: open) != nil { return }
        guard open.count < Self.mostOpen else {
            throw Problem(.notPossibleNow, "\(open.count) of your requests wait for an answer already")
        }
    }

    /// Two scripts that say no more than a name don't own each other's jobs, and still count as one here.
    private func open(by sender: Sender) throws -> [Store.RequestRecord] {
        try store.openRequests().filter { sender.owns($0.sender) || sender == $0.sender }
    }
    private static func same(
        _ kind: ChangeRequest.Kind, _ job: JobID, _ placement: Placement?, _ frames: FrameSet?,
        in open: [Store.RequestRecord]
    ) -> Store.RequestRecord? {
        open.first { $0.kind == kind && $0.job == job && $0.placement == placement && $0.frames == frames }
    }

    /// Keeps what `check` let through.
    func keep(
        _ kind: ChangeRequest.Kind, _ job: JobRecord, to placement: Placement? = nil, ahead: JobRecord? = nil,
        frames: FrameSet? = nil, by sender: Sender, why: String?
    ) throws -> Store.RequestRecord {
        let why = why.flatMap { $0.isEmpty ? nil : $0 }
        if let same = Self.same(kind, job.id, placement, frames, in: try open(by: sender)) {
            if let why { try store.change(request: same.id, why: why) }
            return same
        }
        let now = Date()
        let request = try store.add(
            .init(
                kind: kind, job: job.id, placement: placement, ahead: ahead?.id, frames: frames,
                sender: sender, why: why,
                at: now))
        store.note(
            .requested, "Request \(request.id) by \(sender.name): \(question(request))", for: job.id, at: now)
        return request
    }

    func list() async throws -> RequestsAsk.Answer {
        var open: [ChangeRequest] = []
        for request in try store.openRequests() {
            guard var shown = try shown(request) else { continue }
            if let placement = request.placement {
                shown.effect = try await engine.effect(of: placement, on: request.job)
            }
            open.append(shown)
        }
        return .init(
            open: open, answered: try store.answeredRequests(limit: Self.mostAnswered).compactMap(shown))
    }

    /// - Parameter perform: Does what was asked for, as the owner.
    func answer(
        _ ask: AnswerRequestAsk, perform: @Sendable (Store.RequestRecord) async throws -> Void
    ) async throws -> ChangeRequest {
        guard ask.sender.isPerson == true else {
            throw Problem(.needsApproval, "Only the owner of this Mac can answer a request")
        }
        guard let request = try store.request(ask.request) else {
            throw Problem(.badRequest, "There is no request \(ask.request)")
        }
        guard request.state == .open else {
            throw Problem(
                .notPossibleNow,
                request.state == .expired
                    ? "Request \(request.id) is over, because "
                        + (request.kind == .update
                            ? "that version is installed, or isn't offered any more"
                            : "a job it was about has started, continued or ended")
                    : "Request \(request.id) was \(request.state.rawValue) already")
        }
        // The change comes first. If the service stops in between, the request is still open, and allowing it once more
        // does no harm. The other way round, the answer would be there and the change wouldn't.
        if ask.allows { try await perform(request) }
        let answer: ChangeRequest.State = ask.allows ? .allowed : .declined
        // What was allowed can end the request by itself, such as cancelling the job.
        if try !store.change(request: request.id, from: .open, to: answer, at: Date()) {
            _ = try store.change(request: request.id, from: .expired, to: answer, at: Date())
        }
        if request.job != .noJob {
            store.note(
                .answered, "Request \(request.id) was \(answer.rawValue)", for: request.job, at: Date())
        }
        guard let answered = try store.request(request.id).flatMap(shown) else {
            throw Problem(.internalError, "The answer is saved, and the request can't be read")
        }
        return answered
    }

    private func question(_ request: Store.RequestRecord) -> String {
        (try? shown(request)).flatMap { $0 }.map(Reading.question) ?? request.kind.rawValue
    }

    func shown(_ request: Store.RequestRecord) throws -> ChangeRequest? {
        if request.kind == .update, let version = request.version {
            return ChangeRequest(
                id: request.id, state: request.state, kind: .update, job: .noJob, name: "Bullpen \(version)",
                version: version, requestedBy: request.sender.name, why: request.why, at: request.at,
                answeredAt: request.answeredAt)
        }
        guard let job = try store.job(request.job) else { return nil }
        return ChangeRequest(
            id: request.id, state: request.state, kind: request.kind, job: request.job,
            name: job.request.name,
            placement: request.placement, behindName: try behind(request.placement), ahead: request.ahead,
            aheadName: try request.ahead.flatMap(store.job)?.request.name, frames: request.frames,
            requestedBy: request.sender.name,
            ownedBy: request.sender.owns(job.request.sender) ? nil : job.request.sender.name,
            why: request.why, at: request.at, answeredAt: request.answeredAt)
    }

    private func behind(_ placement: Placement?) throws -> String? {
        guard case .byHand(.after(let other))? = placement else { return nil }
        return try store.job(other)?.request.name
    }
}
