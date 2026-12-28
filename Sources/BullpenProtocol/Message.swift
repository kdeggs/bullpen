import Foundation

/// One question a client can ask the service, with the type of its answer.
///
/// On the wire each message is one line of JSON:
///
///     {"v":"1.0","id":7,"ask":"show","with":{"job":12}}
///     {"v":"1.0","id":7,"answer":{ ... }}
///     {"v":"1.0","id":7,"problem":{"code":"no_such_job","message":"There is no job 12"}}
public protocol Ask: Codable, Sendable {
    associatedtype Answer: Codable & Sendable
    static var name: String { get }
}

public struct Problem: Error, Codable, Hashable, Sendable {
    /// Fixed words a script can check. New ones may appear, so treat an unknown code as a failure.
    public struct Code: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let badRequest = Code(rawValue: "bad_request")
        public static let unknownAsk = Code(rawValue: "unknown_ask")
        public static let versionMismatch = Code(rawValue: "version_mismatch")
        public static let noSuchJob = Code(rawValue: "no_such_job")
        public static let notPossibleNow = Code(rawValue: "not_possible_now")
        public static let needsApproval = Code(rawValue: "needs_approval")
        public static let internalError = Code(rawValue: "internal_error")
    }

    public var code: Code
    /// A plain sentence for a person.
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }
}

/// Turns messages into lines of JSON and back.
public enum Wire {
    /// The longest line either side accepts, so a broken client can't fill the service's memory.
    public static let longestLine = 4 << 20

    public struct Envelope: Decodable, Sendable {
        public let version: ProtocolVersion
        public let id: Int
        public let ask: String?

        enum CodingKeys: String, CodingKey {
            case version = "v"
            case id, ask
        }
    }

    public static func line<A: Ask>(asking ask: A, id: Int) throws -> Data {
        try encode(Asking(version: .current, id: id, ask: A.name, with: ask))
    }

    public static func line(answering id: Int, with answer: some Encodable & Sendable) throws -> Data {
        try encode(Answering(version: .current, id: id, answer: answer))
    }

    public static func line(refusing id: Int, because problem: Problem) throws -> Data {
        try encode(Refusing(version: .current, id: id, problem: problem))
    }

    /// Reads who is asking for what, before the service knows which type to expect.
    public static func envelope(of line: Data) throws(Problem) -> Envelope {
        guard line.count <= longestLine else { throw Problem(.badRequest, "The message is too long") }
        let envelope: Envelope
        do {
            envelope = try decoder.decode(Envelope.self, from: line)
        } catch {
            throw Problem(.badRequest, "The message isn't valid Bullpen JSON")
        }
        guard envelope.version.canTalk(to: .current) else {
            throw Problem(
                .versionMismatch,
                "This client speaks version \(envelope.version), and the service speaks \(ProtocolVersion.current). Update the older one"
            )
        }
        return envelope
    }

    public static func ask<A: Ask>(_ type: A.Type, from line: Data) throws(Problem) -> A {
        do {
            return try decoder.decode(AskBody<A>.self, from: line).with
        } catch {
            throw Problem(.badRequest, "\"\(A.name)\" has a missing or wrong value\(place(of: error))")
        }
    }

    public static func answer<A: Ask>(to type: A.Type, from line: Data) throws -> A.Answer {
        let body = try decoder.decode(AnswerBody<A.Answer>.self, from: line)
        if let problem = body.problem { throw problem }
        guard let answer = body.answer else { throw Problem(.badRequest, "The service sent an empty answer") }
        return answer
    }

    /// Also used for `--json`, so scripts and the service see the same words.
    public static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func place(of error: any Error) -> String {
        let path: [any CodingKey] =
            switch error as? DecodingError {
            case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
                context.codingPath
            case .keyNotFound(let key, let context): context.codingPath + [key]
            default: []
            }
        let names = path.map(\.stringValue).filter { $0 != "with" }
        return names.isEmpty ? "" : ": \(names.joined(separator: "."))"
    }

    private struct Asking<A: Ask>: Encodable {
        let version: ProtocolVersion, id: Int, ask: String, with: A
        enum CodingKeys: String, CodingKey {
            case version = "v"
            case id, ask, with
        }
    }
    private struct Answering<Answer: Encodable>: Encodable {
        let version: ProtocolVersion, id: Int, answer: Answer
        enum CodingKeys: String, CodingKey {
            case version = "v"
            case id, answer
        }
    }
    private struct Refusing: Encodable {
        let version: ProtocolVersion, id: Int, problem: Problem
        enum CodingKeys: String, CodingKey {
            case version = "v"
            case id, problem
        }
    }
    private struct AskBody<A: Ask>: Decodable { let with: A }
    private struct AnswerBody<Answer: Decodable>: Decodable { let answer: Answer?, problem: Problem? }
}
