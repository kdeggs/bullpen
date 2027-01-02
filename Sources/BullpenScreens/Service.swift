import BullpenProtocol
import Foundation

/// Whoever answers questions about the queue. The app talks to the background service, and tests to a pretend one.
public protocol Answering: Sendable {
    func ask<A: Ask>(_ ask: A) async throws -> A.Answer
    /// The version of the messages that it speaks. `nil` before its first answer.
    var version: ProtocolVersion? { get async }
}

/// Keeps one connection to the service and opens another when it is gone.
public actor Line: Answering {
    private let path: String
    private var client: Client?

    public init(home: BullpenHome = BullpenHome()) { path = home.socket }

    public var version: ProtocolVersion? { client?.serviceVersion }

    public func ask<A: Ask>(_ ask: A) async throws -> A.Answer {
        let client = try client ?? Client(path: path)
        self.client = client
        let limit = Task {
            try await Task.sleep(for: .seconds(15))
            // Ends all open questions.
            client.close()
        }
        defer { limit.cancel() }
        do { return try await client.ask(ask) } catch let gone as Client.Unreachable {
            if self.client === client { self.client = nil }
            throw gone
        }
    }
}
