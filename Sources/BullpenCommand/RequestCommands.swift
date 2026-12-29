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
            Changing somebody else's job, or going ahead of it, takes the owner's approval. They answer in the app, or here:

              bullpen allow 3
              bullpen decline 3
            """)
    @OptionGroup var common: Common

    func run() async throws {
        let answer = try await Service.ask(RequestsAsk())
        if common.json { return try printJSON(answer) }
        Out.line(Self.text(answer, .usual()))
    }

    static func text(_ answer: RequestsAsk.Answer, _ style: Style, now: Date = Date()) -> String {
        func line(_ request: ChangeRequest) -> [String] {
            let state =
                switch request.state {
                case .open: ""
                case .allowed: style.good("Allowed. ")
                case .declined: style.warn("Declined. ")
                case .expired: style.dim("Over, the job has ended. ")
                default: request.state.rawValue + ". "
                }
            let who = "\(request.requestedBy), \(Reading.day(request.answeredAt ?? request.at, now: now))"
            return [
                "  \("\(request.id)".padded(5))\(state)\(style.bold(Reading.question(request)))",
                "       \(style.dim(who))",
            ] + (request.why.map { ["       \($0)"] } ?? [])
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

/// Both answers work the same way.
private func answer(_ request: Int, allows: Bool, _ common: Common) async throws {
    // Only a person at this Mac may answer, and never an agent in their name.
    let sender = Caller.sender(as: nil)
    let answered = try await Service.ask(AnswerRequestAsk(request: request, allows: allows, sender: sender))
    if common.json { return try printJSON(answered) }
    let style = Style.usual()
    let question = Reading.question(answered)
    Out.line("\(allows ? style.good("Allowed.") : style.warn("Declined.")) \(style.dim(question))")
}

struct AllowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "allow", abstract: "Allow what somebody asked for. It applies to this request only.")
    @Argument(help: "The number of the request.") var request: Int
    @OptionGroup var common: Common
    func run() async throws { try await answer(request, allows: true, common) }
}

struct DeclineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "decline", abstract: "Decline what somebody asked for. The job stays as it is.")
    @Argument(help: "The number of the request.") var request: Int
    @OptionGroup var common: Common
    func run() async throws { try await answer(request, allows: false, common) }
}
