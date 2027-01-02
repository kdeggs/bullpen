import Foundation

/// Everything the scheduler needs to know at one moment. The service fills it in.
public struct QueueSnapshot: Sendable {
    public var now: Date
    public var mac: MacState
    public var limits: Limits
    public var order: LineOrder
    /// Jobs that are waiting, rendering or on a break. The order doesn't matter.
    public var jobs: [JobFacts]
    /// Jobs that can't run now and haven't ended either, such as paused ones. Jobs that wait for them, or are placed right
    /// behind them, keep waiting.
    public var standingStill: Set<JobID>
    /// Programs of jobs that an earlier service started. They run to their end and never give their place away. On the GPU,
    /// they count in `MacState.outsideGraphicsJobs`.
    public var fromBefore: [ProgramFromBefore]

    public init(
        now: Date, mac: MacState, limits: Limits = Limits(), order: LineOrder = .automatic, jobs: [JobFacts],
        standingStill: Set<JobID> = [], fromBefore: [ProgramFromBefore] = []
    ) {
        self.now = now
        self.mac = mac
        self.limits = limits
        self.order = order
        self.jobs = jobs
        self.standingStill = standingStill
        self.fromBefore = fromBefore
    }
}

/// What a program from before a restart holds, and what it may still take.
public struct ProgramFromBefore: Hashable, Sendable {
    public var job: JobID
    /// The most memory its job is known to use. `nil` until it has been measured.
    public var memoryNeed: Int64?
    public var memoryUsed: Int64

    public init(job: JobID, memoryNeed: Int64?, memoryUsed: Int64) {
        self.job = job
        self.memoryNeed = memoryNeed
        self.memoryUsed = memoryUsed
    }

    var stillToTake: Int64 { max(0, (memoryNeed ?? 0) - memoryUsed) }
}

/// Limits the owner can change. These are the values a new Mac starts with.
public struct Limits: Hashable, Sendable, Codable {
    public var graphicsJobs = 1
    /// How many the owner can allow. They share one GPU, whatever its size, so more of them seldom finish sooner, and
    /// overloading it can reset it.
    public static let mostGraphicsJobs = 2
    public var memoryToKeepFree: Int64 = 8 << 30
    /// With less, macOS itself runs short before anybody notices.
    public static let leastMemoryToKeepFree: Int64 = 2 << 30
    /// With more, hardly any job could start.
    public static func mostMemoryToKeepFree(total: Int64) -> Int64 { total / 4 * 3 }
    /// What a Mac starts with: a quarter of its memory in whole gigabytes, and 8 GB at most.
    public static func usualMemoryToKeepFree(total: Int64) -> Int64 {
        let gigabyte: Int64 = 1 << 30
        return min(8 * gigabyte, max(leastMemoryToKeepFree, total / 4 / gigabyte * gigabyte))
    }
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
    case recoveringFromGPUReset(until: Date)
    case updating
    case queuePaused
}

public struct JobFacts: Hashable, Sendable, Identifiable {
    public enum Phase: Hashable, Sendable {
        case waiting
        /// Rendering a frame. `breakFor` names the job it was asked to stop for after this frame.
        case rendering(breakFor: JobID?)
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
    /// Since when `Decision.front` has named this job without a gap.
    public var frontSince: Date?
    /// The most memory it is known to use. `nil` until it has been measured.
    public var memoryNeed: Int64?
    /// What it holds right now.
    public var memoryUsed: Int64
    /// For the frames still to render. Includes loading whenever its program isn't open, also after a trial frame.
    public var forecast: Forecast
    /// Loading time, spent again if its program has to close for a break.
    public var loadingTime: Double
    public var canBreak: Bool
    /// Seconds this job lost to quick jobs within the window, by the clock: the breaks, and loading its program
    /// again after one. Two quick jobs that run at the same time count once.
    public var quickTimeGiven: Double
    /// The render it went in for, while it runs as a quick guest. Guests aren't interrupted.
    public var guestOf: JobID?
    /// Jobs that must end first.
    public var waitsFor: Set<JobID>
    public var freeDisk: Int64?
    public var isWithinSetHours: Bool

    public init(
        id: JobID, phase: Phase = .waiting, workload: Workload = .gpu, placement: Placement = .automatic,
        placedAt: Date, waitingSince: Date, frontSince: Date? = nil, memoryNeed: Int64? = nil,
        memoryUsed: Int64 = 0, forecast: Forecast = .unknown, loadingTime: Double = 0, canBreak: Bool = false,
        quickTimeGiven: Double = 0, guestOf: JobID? = nil, waitsFor: Set<JobID> = [], freeDisk: Int64? = nil,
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
        self.guestOf = guestOf
        self.waitsFor = waitsFor
        self.freeDisk = freeDisk
        self.isWithinSetHours = isWithinSetHours
    }

    public var isRendering: Bool { if case .rendering = phase { true } else { false } }
    var isOnBreak: Bool { if case .onBreak = phase { true } else { false } }
    var isLoaded: Bool { phase == .onBreak(loaded: true) }
    /// What it will still take on top of what it already holds.
    var stillToTake: Int64 { max(0, (memoryNeed ?? 0) - memoryUsed) }
}
