import Foundation

/// Everything the scheduler needs to know at one moment. The service fills it in.
public struct QueueSnapshot: Sendable {
    public var now: Date
    public var mac: MacState
    public var limits: Limits
    public var order: LineOrder
    /// Jobs that are waiting, rendering or on a break. The order doesn't matter.
    public var jobs: [JobFacts]

    public init(
        now: Date, mac: MacState, limits: Limits = Limits(), order: LineOrder = .automatic, jobs: [JobFacts]
    ) {
        self.now = now
        self.mac = mac
        self.limits = limits
        self.order = order
        self.jobs = jobs
    }
}

/// Limits the owner can change. These are the values a new Mac starts with.
public struct Limits: Hashable, Sendable, Codable {
    public var graphicsJobs = 1
    public var memoryToKeepFree: Int64 = 8 << 30
    public var lowestDiskSpace: Int64 = 50_000_000_000
    /// A job is quick if its whole forecast is within this many seconds.
    public var quickJob: Double = 5 * 60
    /// How long quick jobs may hold up one long render, in seconds out of any `quickWindow`.
    public var quickShare: Double = 10 * 60
    public var quickWindow: Double = 60 * 60
    /// How long the job at the front lets others go around it.
    public var frontPatience: Double = 30 * 60

    public init() {}
}

public struct MacState: Hashable, Sendable {
    public var totalMemory: Int64
    public var freeMemory: Int64
    /// Graphics renders that Bullpen didn't start. They count, and are never touched.
    public var outsideGraphicsJobs: Int
    /// Anything that keeps every job from starting right now.
    public var hold: MacHold?

    public init(totalMemory: Int64, freeMemory: Int64, outsideGraphicsJobs: Int = 0, hold: MacHold? = nil) {
        self.totalMemory = totalMemory
        self.freeMemory = freeMemory
        self.outsideGraphicsJobs = outsideGraphicsJobs
        self.hold = hold
    }
}

public enum MacHold: Hashable, Sendable {
    case battery(percent: Int)
    case someoneIsUsingIt
    case restingAfterChipReset(until: Date)
    case queuePaused
}

public struct JobFacts: Hashable, Sendable, Identifiable {
    public enum Phase: Hashable, Sendable {
        case waiting
        /// `breakAsked` is true once the job has been told to stop after its current frame.
        case rendering(breakAsked: Bool)
        /// Stopped between frames for another job. `loaded` means its program still holds memory.
        case onBreak(loaded: Bool)
    }

    public var id: JobID
    public var phase: Phase
    public var workload: Workload
    public var placement: Placement
    /// When the current placement was chosen. Orders jobs placed by hand.
    public var placedAt: Date
    public var waitingSince: Date
    /// When this job reached the front of the line and found no room, if it is still there.
    public var frontSince: Date?
    /// The most memory it is known to use. `nil` until it has been measured.
    public var memoryNeed: Int64?
    /// What it holds right now.
    public var memoryUsed: Int64
    public var forecast: Forecast
    /// Loading time, spent again if its program has to close for a break.
    public var loadingTime: Double
    public var canBreak: Bool
    /// Seconds of breaks that quick jobs took from this job within the window.
    public var quickTimeGiven: Double
    /// Jobs that must end first.
    public var waitsFor: Set<JobID>
    public var freeDisk: Int64?
    public var isWithinSetHours: Bool

    public init(
        id: JobID, phase: Phase = .waiting, workload: Workload = .graphics, placement: Placement = .automatic,
        placedAt: Date, waitingSince: Date, frontSince: Date? = nil, memoryNeed: Int64? = nil,
        memoryUsed: Int64 = 0, forecast: Forecast = .unknown, loadingTime: Double = 0, canBreak: Bool = false,
        quickTimeGiven: Double = 0, waitsFor: Set<JobID> = [], freeDisk: Int64? = nil,
        isWithinSetHours: Bool = true
    ) {
        self.id = id
        self.phase = phase
        self.workload = workload
        self.placement = placement
        self.placedAt = placedAt
        self.waitingSince = waitingSince
        self.frontSince = frontSince
        self.memoryNeed = memoryNeed
        self.memoryUsed = memoryUsed
        self.forecast = forecast
        self.loadingTime = loadingTime
        self.canBreak = canBreak
        self.quickTimeGiven = quickTimeGiven
        self.waitsFor = waitsFor
        self.freeDisk = freeDisk
        self.isWithinSetHours = isWithinSetHours
    }

    var isRendering: Bool { if case .rendering = phase { true } else { false } }
    var isOnBreak: Bool { if case .onBreak = phase { true } else { false } }
}
