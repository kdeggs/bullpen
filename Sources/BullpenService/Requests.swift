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
        by sender: Sender, why: String?
    ) throws -> Problem {
        let request = try keep(kind, job, to: placement, ahead: ahead, by: sender, why: why)
        let whose = ahead ?? job
        return Problem(
            .needsApproval,
            "\(whose.request.name) belongs to \(whose.request.sender.name), so the owner of this Mac decides. "
                + "Request \(request.id) waits for them", request: request.id)
    }

    func keep(
        _ kind: ChangeRequest.Kind, _ job: JobRecord, to placement: Placement? = nil, ahead: JobRecord? = nil,
        by sender: Sender, why: String?
    ) throws -> Store.RequestRecord {
        let why = why.flatMap { $0.isEmpty ? nil : $0 }
        guard why?.count ?? 0 <= 1000 else {
            throw Problem(.badRequest, "A reason can have up to 1,000 characters")
        }
        let open = try open().filter { sender.owns($0.sender) }
        if let same = open.first(where: { $0.kind == kind && $0.job == job.id && $0.placement == placement })
        {
            if let why { try store.change(request: same.id, why: why) }
            return same
        }
        guard open.count < Self.mostOpen else {
            throw Problem(.notPossibleNow, "\(open.count) of your requests wait for an answer already")
        }
        let now = Date()
        let request = try store.add(
            .init(
                kind: kind, job: job.id, placement: placement, ahead: ahead?.id, sender: sender, why: why,
                at: now))
        store.note(
            .requested, "Request \(request.id) by \(sender.name): \(question(request))", for: job.id, at: now)
        return request
    }

    /// Requests about jobs that have ended need no answer any more.
    func open() throws -> [Store.RequestRecord] {
        try store.openRequests().filter { request in
            guard let job = try store.job(request.job) else { return false }
            // Some of them are about exactly that, such as resuming one that failed.
            let isAboutEnded = [.resume, .resumeReplacing].contains(request.kind.action)
            let isOver = job.state.hasEnded && !(isAboutEnded && job.state != .finished)
            if isOver { _ = try store.change(request: request.id, from: .open, to: .expired, at: Date()) }
            return !isOver
        }
    }

    func list() async throws -> RequestsAsk.Answer {
        var open: [ChangeRequest] = []
        for request in try self.open() {
            guard var shown = try shown(request) else { continue }
            if let placement = request.placement {
                shown.effect = try await engine.effect(of: placement, on: request.job, ahead: request.ahead)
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
        _ = try open()
        guard let request = try store.request(ask.request) else {
            throw Problem(.badRequest, "There is no request \(ask.request)")
        }
        // Before anything happens, so that two answers at the same moment do it once.
        let answer: ChangeRequest.State = ask.allows ? .allowed : .declined
        guard try store.change(request: request.id, from: .open, to: answer, at: Date()) else {
            let state = try store.request(request.id)?.state ?? request.state
            throw Problem(
                .notPossibleNow,
                state == .expired
                    ? "Request \(request.id) is over, because its job has ended"
                    : "Request \(request.id) was \(state.rawValue) already")
        }
        if ask.allows {
            do { try await perform(request) } catch {
                _ = try? store.change(request: request.id, from: answer, to: .open, at: nil)
                throw error
            }
        }
        store.note(.answered, "Request \(request.id) was \(answer.rawValue)", for: request.job, at: Date())
        guard let answered = try store.request(request.id).flatMap(shown) else {
            throw Problem(.internalError, "The answer is saved, and the request can't be read")
        }
        return answered
    }

    private func question(_ request: Store.RequestRecord) -> String {
        (try? shown(request)).flatMap { $0 }.map(Reading.question) ?? request.kind.rawValue
    }

    func shown(_ request: Store.RequestRecord) throws -> ChangeRequest? {
        guard let job = try store.job(request.job) else { return nil }
        return ChangeRequest(
            id: request.id, state: request.state, kind: request.kind, job: request.job,
            name: job.request.name,
            placement: request.placement, ahead: request.ahead,
            aheadName: try request.ahead.flatMap(store.job)?.request.name, requestedBy: request.sender.name,
            why: request.why, at: request.at, answeredAt: request.answeredAt)
    }
}
