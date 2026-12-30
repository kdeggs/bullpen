import ArgumentParser
import BullpenCore
import BullpenProtocol
import Foundation

/// Why somebody wants to change a job that isn't theirs. The owner reads it before they decide.
struct WhyOption: ParsableArguments {
    @Option(
        name: .customLong("why"),
        help: "Why, if the job belongs to somebody else. The owner of this Mac reads it and decides.")
    var text: String?

    /// Says how to find out what became of a request, or prints it for a script.
    static func explain<Answer: Sendable>(
        _ common: Common, _ ask: @Sendable () async throws -> Answer
    ) async throws -> Answer {
        do { return try await ask() } catch let problem as Problem where problem.request != nil {
            if common.json {
                try printJSON(problem)
            } else {
                Out.aside(
                    "\(Style.usual(for: STDERR_FILENO).warn("Waiting for approval.")) \(problem.message).")
                Out.aside("To see the answer:  bullpen requests")
            }
            throw Ended(.needsApproval)
        }
    }
}

struct RequestsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "requests",
        abstract: "Show what waits for the owner of this Mac, and how it was answered.",
        discussion: """
            Changing somebody else's job, or going ahead of it, takes the owner's approval. They answer in the Bullpen app.
            """)
    @OptionGroup var common: Common

    func run() async throws {
        let answer = try await Service.ask(RequestsAsk())
        if common.json { return try printJSON(answer) }
        Out.line(Self.text(answer, .usual()))
    }

    /// What would happen, worked out by the scheduler.
    private static func effect(_ request: ChangeRequest) -> [String] {
        guard let effect = request.effect else { return [] }
        let paused =
            effect.changes.first { $0.job == effect.pauses }?.name ?? effect.pauses.map { "Job \($0)" }
        return (paused.map { ["\($0) would pause after its frame"] } ?? [])
            + effect.changes.compactMap { change in
                guard let then = change.finishThen else { return nil }
                let now = change.finishNow.map { ", instead of \(Reading.day($0.latest))" } ?? ""
                return "\(change.name) would be done by about \(Reading.day(then.latest))\(now)"
            }
    }

    static func text(_ answer: RequestsAsk.Answer, _ style: Style, now: Date = Date()) -> String {
        func line(_ request: ChangeRequest) -> [String] {
            let state =
                switch request.state {
                case .open: ""
                case .allowed: style.good("Allowed. ")
                case .declined: style.warn("Declined. ")
                case .expired:
                    style.dim(
                        request.kind == .update
                            ? "Over, because that version is installed or isn't offered any more. "
                            : "Over, because a job has ended or gone on. ")
                default: request.state.rawValue + ". "
                }
            let who = "\(request.requestedBy), \(Reading.day(request.answeredAt ?? request.at, now: now))"
            return [
                "  \("\(request.id)".padded(5))\(state)\(style.bold(Reading.question(request)))",
                "       \(style.dim(who))",
            ] + (request.why.map { ["       \($0)"] } ?? [])
                + effect(request).map { "       \(style.dim($0))" }
        }
        if answer.open.isEmpty, answer.answered.isEmpty { return "Nothing waits for approval." }
        var lines: [String] = []
        if !answer.open.isEmpty { lines += [style.bold("Waiting for approval")] + answer.open.flatMap(line) }
        if !answer.answered.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines += [style.bold("Answered")] + answer.answered.prefix(10).flatMap(line)
        }
        return lines.joined(separator: "\n")
    }
}
