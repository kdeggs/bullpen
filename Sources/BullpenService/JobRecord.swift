import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation

/// Everything the service remembers about a job.
public struct JobRecord: Hashable, Sendable, Identifiable {
    /// What was asked for. It changes only when someone changes the job.
    public struct Request: Hashable, Sendable, Codable {
        public var name: String
        public var command: [String]
        public var directory: String
        /// `PATH` and the variables the sender named. Never the whole environment.
        public var environment: [String: String]
        public var sender: Sender
        /// Where the frames go, if the sender said so.
        public var folder: String?
        public var frames: FrameSet?
        public var frameCommand: [String]?
        public var testFrames: FrameSet?
        public var firstFrames: FrameSet?
        /// Every nth frame comes before the ones in between.
        public var everyNth: Int?
        /// Whether the job moves to the background once the frames somebody wants to see early are there.
        public var restInBackground: Bool?
        /// A second folder for every finished frame.
        public var copyTo: String?
        public var workload: Workload
        public var memoryBytes: Int64?
        public var expectedSeconds: Double?
        public var waitsFor: [JobID]
        public var allowPauses: Bool
        /// A script that runs in its caller's own terminal and only asked for a turn.
        public var isTurn = false
        /// Whether frames that are in the output folder already make room for the new ones. The old ones are kept apart.
        public var replaces = false
        public var note: String?
    }

    /// The order of its frames, once it is known which ones there are.
    func order(of frames: FrameSet) -> FrameOrder {
        FrameOrder(
            frames: frames, testFrames: request.testFrames ?? FrameSet(),
            firstFrames: request.firstFrames ?? FrameSet(), everyNth: request.everyNth ?? 1)
    }

    /// What Bullpen found out by running the job. It saves asking the program again.
    public struct Findings: Hashable, Sendable, Codable {
        /// The most memory the job has used.
        public var memoryBytes: Int64?
        /// From starting the program until it was ready for the first frame.
        public var loadingSeconds: Double?
        public var scene: SceneFacts?
        /// Where the frames go: what the sender said, or else what the scene says.
        public var folder: String?
        /// Where the frames went before the scene named another folder.
        public var earlierFolders: [String]?
        /// Which version of the scene the program loaded last.
        public var version: String?
        /// When the scene file was saved, as it was when the program loaded it.
        public var sceneSavedAt: Date?
        /// Linked files that couldn't be read, so a change in them goes unnoticed.
        public var uncheckedFiles: [String]?
        /// When the Mac was last hot, or short of memory, while the job rendered.
        public var hotAt: Date?
        public var shortOfMemoryAt: Date?
        /// The drive that copies go to. Another one with the same name isn't used.
        public var copyDrive: String?
        /// Finished frames that render again. Each keeps its record and its files until the new version is in place.
        public var again: FrameSet?
        /// Frames that the checks have sent back once already.
        public var sentBack: FrameSet?
        /// What the owner should know about the output folder.
        public var warnings: [String]?
        /// The drive the frames go to. Another one with the same name isn't used.
        public var volume: OutputFolder.Volume?
        /// From earlier jobs with the same command.
        public var pastSecondsPerFrame: Double?
        public var pastSeconds: Double?
        /// A script that offers pauses between its frames. Nobody knows before it does it for the first time.
        public var offersPauses: Bool?
        /// A script stands still at its checkpoint and waits to hear that it may go on. Until it does, it has no place.
        public var standsStill: Bool?
        /// Who asked for a turn. After a restart of the service, the same program may still say how its script ends.
        public var caller: ProcessIdentity?
        /// Whether the owner of the Mac chose its place in line, and not an agent.
        public var isPlacedByOwner: Bool?
        /// The program that was started last, from before it ran until it was surely gone. After the service restarts, it
        /// may still be running.
        public var program: ProcessIdentity?
        /// Whether whoever asked for a turn has named the script that runs in it, so it heard that it may start.
        public var isScriptNamed: Bool?
        /// When it had used up all the time that the render it held up could give to quick jobs.
        public var overranAt: Date?
        /// Graphics steps inside its program that may still run.
        var steps: [Steps.Running]?
        /// When this render stood still for quick jobs, or loaded its program again after one. Only what still counts.
        public var quickBreaks: [ClosedRange<Date>]?
        /// Since when it stands still for one now.
        public var breakSince: Date?
        /// Since when it has been the first in line that has no room.
        public var frontSince: Date?
        /// How often a frame failed that isn't finished or set aside yet.
        public var failedTries: [Int: Int]?
        /// How often the program didn't start, since it did last.
        public var failedStarts: Int?
        /// One frame was given this many seconds and didn't finish.
        public var frameTakesMoreThan: Double?

        public init() {}
    }

    /// What a restart must not forget. Whether a program is open right now isn't part of it.
    public enum State: String, Hashable, Sendable, Codable {
        case waiting, rendering, paused
        /// Ends after the frame that is rendering.
        case stopping
        case needsApproval = "needs_approval"
        case finished, failed, cancelled

        public var hasEnded: Bool { self == .finished || self == .failed || self == .cancelled }
    }

    public let id: JobID
    public var request: Request
    public var state: State
    public var placement: Placement
    public var placedAt: Date
    public var addedAt: Date
    public var startedAt: Date?
    public var endedAt: Date?
    public var reason: String?
    /// Whether the test frames were approved.
    public var isApproved: Bool
    public var findings = Findings()

    /// Whether a script stands still at its checkpoint, and has a turn to go on with.
    var isStandingStill: Bool {
        request.isTurn && findings.standsStill == true && findings.program != nil
            && [.waiting, .rendering, .paused].contains(state)
    }

    /// The state as it looks after the service or the Mac restarted. Nothing renders any more.
    public var afterRestart: JobRecord {
        var record = self
        if record.state == .rendering { record.state = .waiting }
        if record.state == .stopping { record.state = .cancelled }
        return record
    }
}

/// One frame of a job, once something has happened to it.
public struct FrameRecord: Hashable, Sendable {
    public enum State: String, Hashable, Sendable, Codable {
        /// On its way into the output folder. After a crash, `digest` tells whether the file there is ours.
        case placing
        /// Read back in full and moved into place.
        case done
        /// Every retry failed.
        case failed
    }

    public var job: JobID
    public var frame: Int
    public var state: State
    public var files: [String]
    public var seconds: Double?
    public var attempts: Int
    /// Which version of the scene rendered it.
    public var scene: String?
    /// Identifies the files by their contents.
    public var digest: String?
    /// False when Bullpen can't check files of this format, so only the render program says that they are whole.
    public var isChecked = true
    /// How large its files are together.
    public var bytes: Int64?
    /// Why the last try failed.
    public var reason: String?
    public var at: Date

    /// Whether the frame was rendering at that moment. Its image may be damaged after a GPU reset.
    public func wasRendering(at moment: Date) -> Bool {
        seconds.map { at.addingTimeInterval(-$0)...at ~= moment } ?? false
    }
}

/// One line in the log of a job: something that happened, in one plain sentence.
public struct JobEvent: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case added, started, loaded, frame, retry
        case setAside = "set_aside"
        case paused, resumed, blocked
        case needsApproval = "needs_approval"
        case approved
        case finished, failed, cancelled, changed
        case gpuReset = "gpu_reset"
        /// The Mac was in trouble while the job rendered.
        case hot
        case lowMemory = "low_memory"
        /// Somebody else wants to change it, and the owner's answer.
        case requested, answered
    }

    /// Counts up over all jobs.
    public var number: Int
    public var at: Date
    public var kind: Kind
    public var text: String
}
