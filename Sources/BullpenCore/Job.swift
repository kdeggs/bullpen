import Foundation

/// The number a person types to name a job.
public struct JobID: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public let number: Int
    public init(_ number: Int) { self.number = number }
    /// Stands where a job would, for something that isn't about one. No job ever has this number.
    public static let noJob = JobID(0)
    public init(from decoder: any Decoder) throws {
        number = try decoder.singleValueContainer().decode(Int.self)
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(number)
    }
    public static func < (a: JobID, b: JobID) -> Bool { a.number < b.number }
    public var description: String { "\(number)" }
}

/// What a job mostly uses. GPU jobs share a limit, because too many at once can reset the GPU.
public enum Workload: String, Sendable, Codable, CaseIterable {
    case gpu, cpu
}

/// Where a job stands in line, and who decides that.
public enum Placement: Hashable, Sendable {
    /// Bullpen finds the best spot.
    case automatic
    /// Starts at the next break between frames.
    case first
    /// Runs only when nothing else can use the Mac.
    case background
    /// A person or an agent chose the place. Automatic never moves it.
    case byHand(HandPlace)
}

public enum HandPlace: Hashable, Sendable {
    /// The top of the line, once what is running has finished.
    case next
    /// Right behind another job.
    case after(JobID)
    /// Stays put until someone starts it.
    case hold
}

/// How the whole line is ordered on this Mac.
public enum LineOrder: String, Sendable, Codable, CaseIterable {
    case automatic, asAdded, byHand
}

/// How long a job should take, loading included, and how Bullpen knows.
public enum Forecast: Hashable, Sendable {
    /// From finished frames, past renders or whoever submitted the job.
    case seconds(Double)
    /// Unknown, but one frame can be rendered and measured.
    case needsTrial
    /// Unknown, and the job can't be split into frames.
    case unknown
}
