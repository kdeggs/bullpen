import Foundation

/// One question a client can ask the service, with the type of its answer.
///
/// On the wire each message is one line of JSON:
///
///     {"v":"1.2","id":7,"ask":"show","with":{"job":12}}
///     {"v":"1.2","id":7,"answer":{ ... }}
///     {"v":"1.2","id":7,"problem":{"code":"no_such_job","message":"There is no job 12"}}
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
        /// Somebody has approved test frames, and the scene isn't the one any more that they show.
        public static let sceneChanged = Code(rawValue: "scene_changed")
        /// Somebody else has changed the note that this one was to replace.
        public static let noteChanged = Code(rawValue: "note_changed")
        public static let internalError = Code(rawValue: "internal_error")
    }

    public var code: Code
    /// A plain sentence for a person.
    public var message: String
    /// With `needs_approval`: the request that waits for the owner now.
    public var request: Int?

    public init(_ code: Code, _ message: String, request: Int? = nil) {
        self.code = code
        self.message = message
        self.request = request
    }
}

/// Why the service can't read a message, and which question it was if that much was readable.
public struct Refusal: Error, Hashable, Sendable {
    public var id: Int?
    public var problem: Problem

    public init(id: Int? = nil, _ problem: Problem) {
        self.id = id
        self.problem = problem
    }
}

/// Turns messages into lines of JSON and back.
public enum Wire {
    /// The longest line either side accepts, so a broken client can't fill the service's memory.
    public static let longestLine = 4 << 20
    /// A client can take more, because a long queue makes a long answer.
    public static let longestAnswer = 64 << 20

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

    /// `id` is null in the message when the question's own id couldn't be read.
    public static func line(refusing id: Int?, because problem: Problem) throws -> Data {
        try encode(Refusing(version: .current, id: id, problem: problem))
    }

    /// Reads who is asking for what, before the service knows which type to expect.
    public static func envelope(of line: Data) throws(Refusal) -> Envelope {
        guard line.count <= longestLine else {
            throw Refusal(Problem(.badRequest, "The message is too long"))
        }
        let id = id(of: line)
        // The version comes first, because everything else may look different in another one.
        let version: ProtocolVersion
        do {
            version = try decoder.decode(VersionOnly.self, from: line).v
        } catch {
            let place = place(of: error)
            throw Refusal(
                id: id,
                Problem(
                    .badRequest,
                    place.isEmpty
                        ? "The message isn't valid Bullpen JSON"
                        : "The message has a missing or wrong value\(place)"))
        }
        guard version.canTalk(to: .current) else {
            throw Refusal(id: id, mismatch(client: version, service: .current))
        }
        do {
            return try decoder.decode(Envelope.self, from: line)
        } catch {
            throw Refusal(
                id: id, Problem(.badRequest, "The message has a missing or wrong value\(place(of: error))"))
        }
    }

    private static func mismatch(client: ProtocolVersion, service: ProtocolVersion) -> Problem {
        Problem(
            .versionMismatch,
            "This client speaks version \(client), and the service speaks \(service). Update the older one")
    }

    public static func ask<A: Ask>(_ type: A.Type, from line: Data) throws(Problem) -> A {
        do {
            // A question with nothing to add may leave out `with`.
            return try decoder.decode(AskBody<A>.self, from: line).with
                ?? decoder.decode(A.self, from: Data("{}".utf8))
        } catch {
            throw Problem(.badRequest, "\"\(A.name)\" has a missing or wrong value\(place(of: error))")
        }
    }

    /// Which question an answer or refusal belongs to, or `nil` if the service couldn't read that.
    public static func id(of line: Data) -> Int? { try? decoder.decode(IDOnly.self, from: line).id }

    public static func version(of line: Data) -> ProtocolVersion? {
        try? decoder.decode(VersionOnly.self, from: line).v
    }

    public static func answer<A: Ask>(to type: A.Type, from line: Data) throws -> A.Answer {
        let version = try decoder.decode(VersionOnly.self, from: line).v
        guard version.canTalk(to: .current) else { throw mismatch(client: .current, service: version) }
        let body = try decoder.decode(AnswerBody<A.Answer>.self, from: line)
        if let problem = body.problem { throw problem }
        guard let answer = body.answer else { throw Problem(.badRequest, "The service sent an empty answer") }
        return answer
    }

    /// Also used for `--json`, so scripts and the service see the same words.
    public static func encode(_ value: some Encodable, isReadable: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if isReadable { encoder.outputFormatting.insert(.prettyPrinted) }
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
        var names: [String] = []
        for key in path where key.stringValue != "with" {
            // The names of environment variables are the sender's own.
            let name = names.last == "environment" ? key.stringValue : inJSON(key.stringValue)
            names.append(key.intValue.map(String.init) ?? name)
        }
        return names.isEmpty ? "" : ": \(names.joined(separator: "."))"
    }

    /// The way a field is spelled in the message, such as `frame_command`.
    private static func inJSON(_ name: String) -> String {
        name.reduce(into: "") { $0 += $1.isUppercase ? "_" + $1.lowercased() : String($1) }
    }

    private struct VersionOnly: Decodable { let v: ProtocolVersion }
    private struct IDOnly: Decodable { let id: Int }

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
        let version: ProtocolVersion, id: Int?, problem: Problem
        enum CodingKeys: String, CodingKey {
            case version = "v"
            case id, problem
        }
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(version, forKey: .version)
            try container.encode(id, forKey: .id)
            try container.encode(problem, forKey: .problem)
        }
    }
    private struct AskBody<A: Ask>: Decodable { let with: A? }
    private struct AnswerBody<Answer: Decodable>: Decodable { let answer: Answer?, problem: Problem? }
}
