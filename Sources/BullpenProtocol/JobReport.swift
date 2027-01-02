import BullpenCore
import Foundation

/// A job as every client sees it. This is what `bullpen status <job> --json` prints.
///
/// A value that isn't known is left out. It is never zero or a guess.
public struct JobReport: Codable, Hashable, Sendable {
    /// New states may appear within version 1. Go by `hasEnded` of the report for one you don't know.
    public struct State: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let held = State(rawValue: "held")
        public static let waiting = State(rawValue: "waiting")
        public static let rendering = State(rawValue: "rendering")
        /// Stands still between frames so another job can run.
        public static let pausedForJob = State(rawValue: "paused_for_job")
        public static let paused = State(rawValue: "paused")
        public static let needsApproval = State(rawValue: "needs_approval")
        public static let finished = State(rawValue: "finished")
        public static let failed = State(rawValue: "failed")
        public static let cancelled = State(rawValue: "cancelled")
    }

    public var job: JobID
    public var name: String
    public var state: State
    /// Why it isn't rendering, or why it failed or was cancelled, as one plain sentence.
    public var reason: String?
    public var framesDone: Int?
    public var framesTotal: Int?
    /// It renders frames, and how many is only known once its scene has been read. Missing otherwise.
    public var awaitsScene: Bool?
    public var timeLeft: TimeLeft?
    public var submittedBy: String
    public var addedAt: Date
    public var startedAt: Date?
    public var endedAt: Date?
    /// From the start to the end, in seconds. Missing if it went on after it had ended once, because nobody worked in between.
    public var took: Double?
    public var command: [String]
    public var folder: String?
    /// Missing for a script that runs in a terminal of its own, whose output stays there.
    public var log: String?
    public var note: String?
    /// Such as "Blender 5.2.3".
    public var program: String?
    public var engine: String?
    public var width: Int?
    public var height: Int?
    /// A picture that says how the scene shows its light, if the frames hold light and no view, such as OpenEXR.
    public var look: String?
    public var workload: Workload?
    /// How much memory Bullpen keeps free for it before it starts.
    public var memoryNeeded: Int64?
    /// Of all finished frames.
    public var secondsPerFrame: Double?
    public var latestFrame: LatestFrame?
    /// The newest one that its script has named.
    public var image: JobImage?
    /// Where it stands in line, unless Bullpen decides.
    public var placement: Placement?
    /// It goes on only when somebody does something: approves it, or resumes it. Anything else it waits for, such as
    /// power, a drive or its hours, ends by itself.
    public var needsAnswer: Bool?
    /// Rendered frames that wait, because other files with their names are in the output folder. Resuming with
    /// `resume_replacing` puts them into place and keeps the other files as previous versions.
    public var framesInTheWay: FrameSet?
    /// A program of it runs right now, whatever its state says. After a restart of the service, one from before may still
    /// finish while the job waits. Ending the job ends that program.
    public var isAtWork: Bool?
    /// How many finished frames will be rendered again. That is why a job that had ended is in the queue once more.
    public var rerenders: Int?
    /// The request that waits for the owner, right after a job was added that wants to go ahead of somebody else's.
    public var request: Int?
    /// The jobs that have to end or take a break before this one can start. Only in the answer to `show`.
    public var behind: [JobID]?
    /// Only in the answer to `show`.
    public var details: Details?
    /// Only in the answer to `show`, and only if the question wants it.
    public var again: Again?

    /// The service gives every ended job an end time, and takes it away if the job goes back in line. That way a
    /// client can also tell for a state added later.
    public var hasEnded: Bool {
        switch state {
        case .finished, .failed, .cancelled: true
        case .held, .waiting, .rendering, .pausedForJob, .paused, .needsApproval: false
        default: endedAt != nil
        }
    }

    public init(
        job: JobID, name: String, state: State, reason: String? = nil, framesDone: Int? = nil,
        framesTotal: Int? = nil, timeLeft: TimeLeft? = nil, submittedBy: String, addedAt: Date,
        startedAt: Date? = nil,
        endedAt: Date? = nil, command: [String], folder: String? = nil, log: String? = nil,
        note: String? = nil
    ) {
        self.job = job
        self.name = name
        self.state = state
        self.reason = reason
        self.framesDone = framesDone
        self.framesTotal = framesTotal
        self.timeLeft = timeLeft
        self.submittedBy = submittedBy
        self.addedAt = addedAt
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.command = command
        self.folder = folder
        self.log = log
        self.note = note
    }
}

extension JobReport {
    /// The frame that was finished last.
    public struct LatestFrame: Codable, Hashable, Sendable {
        public var frame: Int
        /// Its image. If the frame has several files, the first one by name.
        public var file: String?
        public var seconds: Double?
        public var at: Date
        /// As in the report of the job, if this one was rendered with another look.
        public var look: String?
        /// The size of the file when it was finished, and when it was saved. Only for a job with a single frame, whose
        /// file another job can replace.
        public var bytes: Int64?
        public var savedAt: Date?
        public init(frame: Int, file: String?, seconds: Double?, at: Date, look: String? = nil) {
            self.look = look
            self.frame = frame
            self.file = file
            self.seconds = seconds
            self.at = at
        }
    }

    /// What a new session needs to pick up a job.
    public struct Details: Codable, Hashable, Sendable {
        public struct Scene: Codable, Hashable, Sendable {
            public var program: String?
            public var engine: String?
            public var width: Int?
            public var height: Int?
            public var samples: Int?
            public var format: String?
            /// Bits for each color of a pixel in the file.
            public var bitDepth: Int?
            public var fps: Double?
            /// Such as "GPU".
            public var device: String?
            public var noiseThreshold: Double?
            public var denoiser: String?
            /// How long the shutter is open, as a part of a frame. Missing without motion blur.
            public var shutter: Double?
            /// Such as "AgX, High Contrast".
            public var color: String?
            /// Since the program loaded it. The render goes on with the version it loaded.
            public var changedAt: Date?
            /// Finished frames from an older version of the scene.
            public var olderFrames: FrameSet?
            /// `false` if Bullpen couldn't read the scene file, so nobody can say which version a frame is from. `nil` for a
            /// command without a scene file.
            public var isVersionKnown: Bool?
            /// Linked files that couldn't be read, so a change in them goes unnoticed.
            public var uncheckedFiles: Int?
            public init() {}
        }
        public struct Current: Codable, Hashable, Sendable {
            public var frame: Int
            public var began: Date
            public var sample: Int?
            public var samples: Int?
            public init(frame: Int, began: Date, sample: Int? = nil, samples: Int? = nil) {
                self.frame = frame
                self.began = began
                self.sample = sample
                self.samples = samples
            }
        }
        public struct FrameTime: Codable, Hashable, Sendable {
            public var frame: Int
            public var seconds: Double
            public init(frame: Int, seconds: Double) {
                self.frame = frame
                self.seconds = seconds
            }
        }

        /// How long the finished frames took.
        public struct Timing: Codable, Hashable, Sendable {
            public var averageSeconds: Double
            /// Of the last ten. Missing with fewer than that.
            public var recentSeconds: Double?
            public var fastest: FrameTime
            public var slowest: FrameTime
            public init(
                averageSeconds: Double, recentSeconds: Double?, fastest: FrameTime, slowest: FrameTime
            ) {
                self.averageSeconds = averageSeconds
                self.recentSeconds = recentSeconds
                self.fastest = fastest
                self.slowest = slowest
            }
        }

        /// A second folder for finished frames.
        public struct Copies: Codable, Hashable, Sendable {
            public var folder: String
            /// Copied, and read back.
            public var frames: Int
            public var framesLeft: Int
            /// Why the others can't be copied right now. It is tried again by itself.
            public var problem: String?
            public init(folder: String, frames: Int, framesLeft: Int, problem: String? = nil) {
                self.folder = folder
                self.frames = frames
                self.framesLeft = framesLeft
                self.problem = problem
            }
        }

        /// All that its script has named, the newest first. The service keeps the last 20.
        public var images: [JobImage]?
        /// Files that were saved again, replaced or removed between submitting the job and its start. It started with the
        /// newer versions.
        public var filesChanged: [FileChange]?
        public var current: Current?
        /// Finished frames that render again. Until then, the version before is there.
        public var framesAgain: FrameSet?
        /// What the GPU has used for this render so far, added up from its power. An estimate, and missing if another render
        /// used it too.
        public var gpuWattHours: Double?
        /// What the finished frames take on the drive, as far as it is known.
        public var bytes: Int64?
        /// What the others should take. An estimate.
        public var bytesLeft: Int64?
        public var copies: Copies?
        /// The command for the end of the job.
        public var afterwards: [String]?
        public var timing: Timing?
        /// Finished frames that took more than one try.
        public var framesRerendered: FrameSet?
        public var scene: Scene?
        public var frames: FrameSet?
        public var framesFailed: FrameSet?
        /// Finished frames in a format that Bullpen can't check.
        public var framesUnchecked: FrameSet?
        /// Frames that were rendering when the GPU was reset. They may be damaged.
        public var framesDuringReset: FrameSet?
        public var testFrames: FrameSet?
        /// The finished test frames in their order, while they wait for approval.
        public var testResults: [LatestFrame]?
        /// In the order they were finished, the last 200 unless the question asks for every one.
        public var frameTimes: [FrameTime]?
        public var memoryBytes: Int64?
        public var waitsFor: [JobID]?
        public var warnings: [String]?
        /// The job this one pauses for after the current frame.
        public var pausesFor: JobID?
        /// Which place in line it has, starting at 1.
        public var line: Int?
        public init() {}
    }
}

/// A forecast, always a range, always with what it is based on.
public struct TimeLeft: Codable, Hashable, Sendable {
    /// New ones may appear within version 1.
    public struct Basis: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let recentFrames = Basis(rawValue: "recent_frames")
        public static let pastRender = Basis(rawValue: "past_render")
        public static let submitter = Basis(rawValue: "submitter")
    }

    public var leastSeconds: Double
    public var mostSeconds: Double
    public var basedOn: Basis
    /// When the job should be done, with everything that comes before it. Missing while nobody can say, such as for a
    /// paused job.
    public var earliestFinish: Date?
    public var latestFinish: Date?
    /// Why it takes longer than before, in one sentence, if a reading of the Mac shows a likely reason.
    public var slowdown: String?

    public init(leastSeconds: Double, mostSeconds: Double, basedOn: Basis) {
        self.leastSeconds = leastSeconds
        self.mostSeconds = mostSeconds
        self.basedOn = basedOn
    }
}
