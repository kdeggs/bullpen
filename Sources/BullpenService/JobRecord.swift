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
        /// The name of the plug-in that renders it. It stays the same, whatever is added or removed later.
        public var plugin: String?
        public var testFrames: FrameSet?
        public var firstFrames: FrameSet?
        /// Every nth frame comes before the ones in between.
        public var everyNth: Int?
        /// Whether the job moves to the background once the frames somebody wants to see early are there.
        public var restInBackground: Bool?
        /// A second folder for every finished frame.
        public var copyTo: String?
        /// What runs once when the job ends.
        public var afterwards: [String]?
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
        /// The files it reads, as they were when it was submitted.
        public var inputs: [InputFile]?
        /// The earlier job that this one was added again from.
        public var like: JobID?
        /// The project of that one. Whoever adds it again, from wherever, goes on with the same work.
        public var earlierProject: String?

        /// The folder that says which work it is part of.
        var project: String { earlierProject ?? sender.project ?? directory }
    }

    /// From now on, its place is for the rest. The one for the early frames is kept for another job like this one.
    mutating func placeRest(_ placement: Placement) {
        // Whoever held it has let it go on.
        findings.earlyPlacement = self.placement == .byHand(.hold) ? .automatic : self.placement
        request.restInBackground = nil
        self.placement = placement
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
        /// How each version of the scene shows its light. Frames keep the look that they were rendered with.
        var looks: [String: String]?
        /// When the scene file was saved, as it was when the program loaded it.
        public var sceneSavedAt: Date?
        /// Linked files that couldn't be read, so a change in them goes unnoticed.
        public var uncheckedFiles: [String]?
        /// When the Mac was last hot, or short of memory, while the job rendered.
        public var hotAt: Date?
        public var shortOfMemoryAt: Date?
        /// The drive that copies go to. Another one with the same name isn't used.
        public var copyDrive: String?
        /// Frames that somebody chose to render again.
        public var again: Again?
        /// New versions of a cancelled job whose move had begun. If it is finished later, they are what is there.
        var unfinished: [Int: FrameRecord]?
        /// The job has ended, and its command for that hasn't run yet.
        var isCommandDue: Bool?
        /// Whether it started once more after it had ended.
        var wentOn: Bool?
        /// Somebody has taken the job off the lists after it ended. It comes back if it renders again.
        var isRemoved: Bool?
        /// Whether the owner wanted flagged frames sent back when the job ended.
        var sendsBack: Bool?
        /// Frames that the checks have sent back once already.
        public var sentBack: FrameSet?
        /// Which of its files weren't the same any more when it started. Empty if all of them were.
        public var filesChanged: [FileChange]?
        /// It has rendered nothing but trial frames since it was added, so its files are looked at once more.
        var hadOnlyTrial: Bool?
        /// What the GPU used while this was the only render, and for how long that was measured.
        public var energyJoules: Double?
        public var energySeconds: Double?
        /// How long it rendered without a reading, or beside something else that uses the GPU.
        var unmeasuredSeconds: Double?
        /// Where the job stood for its early frames, once the rest has a place of its own.
        var earlyPlacement: Placement?
        /// What the owner should know about the output folder.
        public var warnings: [String]?
        /// Pictures that were in the output folder before the first frame, with frame numbers of this job.
        public var framesThere: FramesThere?
        /// Frames that are rendered and wait, because other files are in their place.
        public var inTheWay: FrameSet?
        mutating func noLongerInTheWay(_ frames: FrameSet) {
            let left = inTheWay?.subtracting(frames)
            inTheWay = left?.isEmpty == false ? left : nil
        }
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

    /// Frames that render again, and what becomes of the job after them.
    ///
    /// Each frame keeps its files until the new version is in place.
    public struct Again: Hashable, Sendable, Codable {
        public struct End: Hashable, Sendable, Codable {
            var state: State
            var reason: String?
        }
        /// The ones that are left.
        public var frames = FrameSet()
        /// The ones that failed on every retry.
        var failed: FrameSet?
        /// How many failed one after the other, and why the last one did.
        var inARow: Int?
        var reason: String?
        /// Records of the versions that new ones are replacing right now.
        var earlier: [Int: FrameRecord]?
        /// How the job had ended before. It renders nothing else then, and ends the same way.
        var before: End?
        var askedAt: Date?
        /// Asked for since the job looked last. What is rendering at that moment began too early to be the answer.
        var new: FrameSet?
        /// Which ones had failed when somebody asked.
        var failedBefore: FrameSet?
    }

    /// `nil` if no frame is left to render again. What a job that has ended left over isn't on its way any more.
    var framesAgain: FrameSet? {
        guard !state.hasEnded, let frames = findings.again?.frames, !frames.isEmpty else { return nil }
        return frames
    }
    /// Whether it renders the chosen frames and nothing else.
    var rendersOnlyAgain: Bool { findings.again?.before != nil && !state.hasEnded }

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

    /// How much memory to keep free for it, or `nil` if nobody knows.
    ///
    /// A script or a command in one piece can use little for a long time, such as while it builds its scene. Nothing tells
    /// when it has reached its peak, so what was measured never counts for less than what the sender said. A render with
    /// frames is measured once it has finished one.
    var memoryNeed: Int64? {
        guard request.isTurn || isWhole else { return findings.memoryBytes ?? request.memoryBytes }
        return [findings.memoryBytes, request.memoryBytes].compactMap(\.self).max()
    }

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
extension JobRecord {
    /// How a frame shows its light, going by the version of the scene that rendered it.
    func look(of scene: String?) -> String? {
        scene.flatMap { findings.looks?[$0] } ?? findings.scene?.look
    }
}

public struct FrameRecord: Hashable, Sendable, Codable {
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
    /// Tells its files from others with the same contents, by when they were saved.
    public var stamp: String?
    /// False when Bullpen can't check files of this format, so only the render program says that they are whole.
    public var isChecked = true
    /// Whether it replaced a version that was finished.
    public var isAgain = false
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
