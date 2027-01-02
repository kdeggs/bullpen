import BullpenCore
import Foundation

/// The whole queue: what is running, next, waiting and lately finished.
public struct StatusAsk: Ask {
    public static let name = "status"
    public init() {}

    public struct Answer: Codable, Hashable, Sendable {
        public var rendering: [JobReport]
        /// Next one first.
        public var line: [JobReport]
        public var ended: [JobReport]
        /// When everything should be done.
        public var finish: Finish?
        /// What waits for the owner to decide, oldest first. Missing if there is nothing.
        public var requests: [ChangeRequest]?

        public struct Finish: Codable, Hashable, Sendable {
            /// Missing if nobody can say it for any job.
            public var earliest: Date?
            public var latest: Date?
            /// Jobs that aren't counted, because nobody knows when they are done. They may be on hold, or behind one that is.
            public var unknownJobs: Int
            public init(earliest: Date?, latest: Date?, unknownJobs: Int) {
                self.earliest = earliest
                self.latest = latest
                self.unknownJobs = unknownJobs
            }
        }

        public init(rendering: [JobReport], line: [JobReport], ended: [JobReport]) {
            self.rendering = rendering
            self.line = line
            self.ended = ended
        }
    }
}

/// One job with all its `details`.
public struct ShowAsk: Ask {
    public static let name = "show"
    public typealias Answer = JobReport
    public var job: JobID
    /// With this, `frame_times` has every finished frame and not only the last 200.
    public var everyFrame: Bool?
    /// With this, `again` in the answer has what it takes to add another job like it. It is refused for a script that
    /// took a turn, because only its own terminal can start that.
    public var again: Bool?
    public init(job: JobID, everyFrame: Bool? = nil, again: Bool? = nil) {
        self.job = job
        self.everyFrame = everyFrame
        self.again = again
    }
}

/// Who submits a job. The same agent in the same project counts as the same one.
///
/// This prevents mistakes between agents of one person. It isn't a security barrier.
public struct Sender: Codable, Hashable, Sendable {
    public var name: String
    public var project: String?
    /// The agent's session, if it has one.
    public var session: String?
    /// The owner of the Mac in person, who may change every job.
    public var isPerson: Bool?

    public init(name: String, project: String? = nil, session: String? = nil, isPerson: Bool? = nil) {
        self.name = name
        self.project = project
        self.session = session
        self.isPerson = isPerson
    }

    /// Without a project only the same session counts, or any two scripts would own each other's jobs. So the
    /// command always sends a project, and for a person in Terminal that is the folder they are in.
    public func owns(_ other: Sender) -> Bool {
        if isPerson == true { return true }
        guard name == other.name, project == other.project else { return false }
        return project != nil || (session != nil && session == other.session)
    }
    /// What to call the sender of another job. Someone with the same name hears where that one works.
    public func words(for other: Sender) -> String {
        guard name == other.name, project != other.project, let project = other.project else {
            return other.name
        }
        return "\(other.name) in \(project)"
    }
}

public struct AddAsk: Ask {
    public static let name = "add"
    public typealias Answer = JobReport

    public var command: [String]
    public var directory: String
    /// Only `PATH` and the variables the sender named. Never the whole environment.
    public var environment: [String: String]
    public var sender: Sender
    /// An earlier job of the same sender. Its `PATH` and its variables are used too, where `environment` has none of that
    /// name.
    public var like: JobID?
    public var name: String?
    public var folder: String?
    public var frames: FrameSet?
    public var frameCommand: [String]?
    public var testFrames: FrameSet?
    public var firstFrames: FrameSet?
    /// Renders every nth frame before the ones in between, for an early look at the whole shot.
    public var everyNth: Int?
    /// Moves the job to the background once the test frames, the first frames and every nth frame are there.
    public var restInBackground: Bool?
    /// A second folder. Every finished frame is copied there, and each copy is read back.
    public var copyTo: String?
    /// Runs once when the job ends, whichever way, in the folder of the job. `{job}`, `{name}`, `{state}`, `{folder}` and
    /// `{reason}` in it say what became of the job, and so do the variables `BULLPEN_JOB`, `BULLPEN_STATE` and so on.
    public var afterwards: [String]?
    public var workload: Workload?
    public var memoryBytes: Int64?
    public var expectedSeconds: Double?
    public var waitsFor: [JobID]?
    /// Whether the job may pause between frames so another job can run.
    public var allowPauses: Bool?
    /// Whether frames that are there already make room for the new ones. The old ones are kept apart.
    public var replaces: Bool?
    /// If that needs the owner, the job is added with an automatic place, and `request` in the answer says who decides.
    public var placement: Placement?
    /// For the owner, if they have to decide.
    public var why: String?
    public var note: String?
    /// The files it reads, as they are now. The service says if one is saved again before the job starts.
    public var inputs: [InputFile]?

    public init(command: [String], directory: String, environment: [String: String], sender: Sender) {
        self.command = command
        self.directory = directory
        self.environment = environment
        self.sender = sender
    }
}

public struct ControlAsk: Ask {
    public static let name = "control"
    public typealias Answer = JobReport

    public enum Action: String, Codable, Sendable, CaseIterable {
        case pause, resume, cancel, approve
        case stopAfterFrame = "stop_after_frame"
        /// Like `resume`, and files that are in the way make room. The old ones are kept apart.
        case resumeReplacing = "resume_replacing"
    }

    public var job: JobID
    public var action: Action
    public var sender: Sender
    /// For the owner, if they have to decide.
    public var why: String?
    /// With `approve`: whether the rest may render from another version of the scene than the test frames.
    public var evenIfChanged: Bool?

    public init(job: JobID, action: Action, sender: Sender, why: String? = nil, evenIfChanged: Bool? = nil) {
        self.job = job
        self.action = action
        self.sender = sender
        self.why = why
        self.evenIfChanged = evenIfChanged
    }
}

public struct PriorityAsk: Ask {
    public static let name = "priority"
    public typealias Answer = JobReport

    public var job: JobID
    public var placement: Placement
    public var sender: Sender
    /// For the owner, if they have to decide.
    public var why: String?

    public init(job: JobID, placement: Placement, sender: Sender, why: String? = nil) {
        self.job = job
        self.placement = placement
        self.sender = sender
        self.why = why
    }
}

/// Changes the note a job carries for the next session.
public struct NoteAsk: Ask {
    public static let name = "note"
    public typealias Answer = JobReport

    public var job: JobID
    public var note: String
    public var sender: Sender
    /// The note that the sender has seen, empty for none. If the job has another one by now, that one stays.
    public var replaces: String?
    /// The first version of a service that looks at `replaces`. An older one overwrites whatever is there.
    public static let comparesSince = ProtocolVersion(major: 1, minor: 2)

    public init(job: JobID, note: String, sender: Sender, replaces: String? = nil) {
        self.job = job
        self.note = note
        self.sender = sender
        self.replaces = replaces
    }
}

/// What happened to a job, oldest first.
public struct LogAsk: Ask {
    public static let name = "log"

    public var job: JobID
    /// Only lines with a higher number than this.
    public var after: Int?

    public init(job: JobID, after: Int? = nil) {
        self.job = job
        self.after = after
    }

    public struct Line: Codable, Hashable, Sendable {
        public var number: Int
        public var at: Date
        /// New kinds may appear within version 1.
        public var kind: String
        public var text: String

        public init(number: Int, at: Date, kind: String, text: String) {
            self.number = number
            self.at = at
            self.kind = kind
            self.text = text
        }
    }
    public struct Answer: Codable, Hashable, Sendable {
        public var lines: [Line]
        /// There are more. Ask again with the number of the last one as `after`.
        public var isCut: Bool?
        public init(lines: [Line], isCut: Bool? = nil) {
            self.lines = lines
            self.isCut = isCut
        }
    }
}

/// Without a name it lists all settings. With a value it changes one first.
public struct SettingsAsk: Ask {
    public static let name = "settings"

    public var name: String?
    public var value: String?
    /// Needed for a setting that only the owner of the Mac may turn on, such as `look-for-updates`.
    public var sender: Sender?

    public init(name: String? = nil, value: String? = nil, sender: Sender? = nil) {
        self.name = name
        self.value = value
        self.sender = sender
    }

    public struct Setting: Codable, Hashable, Sendable {
        public var name: String
        public var title: String
        /// The way it is typed.
        public var value: String
        /// The way it reads.
        public var text: String
        /// The highest value on this Mac, if that depends on the Mac.
        public var most: String?

        public init(name: String, title: String, value: String, text: String, most: String? = nil) {
            self.name = name
            self.title = title
            self.value = value
            self.text = text
            self.most = most
        }
    }
    public struct Answer: Codable, Hashable, Sendable {
        public var settings: [Setting]
        public init(settings: [Setting]) { self.settings = settings }
    }
}

public struct MacAsk: Ask {
    public static let name = "mac"
    public typealias Answer = MacReport
    /// Adds the programs that use the most CPU and memory.
    public var programs: Bool?
    /// Adds the readings of the last few minutes.
    public var history: Bool?
    public init(programs: Bool? = nil, history: Bool? = nil) {
        self.programs = programs
        self.history = history
    }
}

/// What went wrong lately, over all jobs: crashes, GPU resets, full or missing drives.
public struct IssuesAsk: Ask {
    public static let name = "issues"
    public init() {}

    public struct Issue: Codable, Hashable, Sendable {
        public var at: Date
        /// The same words as in the log of a job. New ones may appear within version 1.
        public var kind: String
        public var text: String
        /// Missing for something that hit no job.
        public var job: JobID?
        public var name: String?
        public init(at: Date, kind: String, text: String, job: JobID? = nil, name: String? = nil) {
            self.at = at
            self.kind = kind
            self.text = text
            self.job = job
            self.name = name
        }
    }
    public struct Answer: Codable, Hashable, Sendable {
        /// Newest first.
        public var issues: [Issue]
        /// How many days they go back.
        public var days: Int
        public init(issues: [Issue], days: Int) {
            self.issues = issues
            self.days = days
        }
    }
}

/// Which service this is.
public struct AboutAsk: Ask {
    public static let name = "about"
    public init() {}

    public struct Answer: Codable, Hashable, Sendable {
        public var version: String
        public var process: Int32
        /// It was just installed, and could still be undone.
        public var isOnTrial: Bool?
        public init(version: String, process: Int32, isOnTrial: Bool? = nil) {
            self.version = version
            self.process = process
            self.isOnTrial = isOnTrial
        }
    }
}

/// Makes room for an update. From here on nothing new starts, and renders pause after their frame. Commands in one piece
/// run to their end, and scripts in turns go on, because an update doesn't touch them.
///
/// Ask again every second or so. The queue goes on by itself when nobody has asked for a while.
public struct UpdateAsk: Ask {
    public static let name = "prepare_update"
    /// Goes on with the queue right away.
    public var isCalledOff: Bool?
    public init(isCalledOff: Bool? = nil) { self.isCalledOff = isCalledOff }

    public struct Answer: Codable, Hashable, Sendable {
        /// What still has to end. When this is empty, the service can be replaced.
        public var waitsFor: [JobReport]
        public init(waitsFor: [JobReport]) { self.waitsFor = waitsFor }
    }
}

// MARK: - Turns

/// Puts a script in line that its caller runs itself. The turn belongs to this connection, and ends with it.
///
/// Next comes `turn_wait`, then the script, then `turn_end`.
public struct TurnAsk: Ask {
    public static let name = "turn"
    public typealias Answer = JobReport

    public var command: [String]
    public var directory: String
    public var sender: Sender
    public var name: String?
    public var note: String?
    public var workload: Workload?
    public var memoryBytes: Int64?
    public var expectedSeconds: Double?
    public var waitsFor: [JobID]?
    public var placement: Placement?
    /// Whether the script calls `turn_checkpoint` between its frames.
    public var allowPauses: Bool?
    /// As in `add`. Whoever asked for the turn looks at them again before it runs the script, because the service may not
    /// be allowed to open their folders.
    public var inputs: [InputFile]?

    public init(command: [String], directory: String, sender: Sender) {
        self.command = command
        self.directory = directory
        self.sender = sender
    }
}

/// For a script that already runs inside a job. Answers once it may run in the place that job holds.
///
/// Processor work may run at once, and graphics work runs one at a time within a job.
public struct TurnInsideAsk: Ask {
    public static let name = "turn_inside"
    public var job: JobID
    public var command: [String]
    public var workload: Workload?
    /// The program that runs now. Send this again with it once the script has started, and after the service restarted.
    /// Its place stays taken for as long as it runs.
    public var process: Int32?

    public init(job: JobID, command: [String], workload: Workload? = nil, process: Int32? = nil) {
        self.job = job
        self.command = command
        self.workload = workload
        self.process = process
    }

    public struct Answer: Codable, Hashable, Sendable {
        /// If not, the job was cancelled, unless `needsTurn` is true.
        public var mayRun: Bool
        /// The program isn't part of that job, or the job holds no place now. Ask for a `turn` instead.
        public var needsTurn: Bool?
        public init(mayRun: Bool, needsTurn: Bool? = nil) {
            self.mayRun = mayRun
            self.needsTurn = needsTurn
        }
    }
}

/// Answers once the script may run, or never will.
public struct TurnWaitAsk: Ask {
    public static let name = "turn_wait"
    public var job: JobID
    public init(job: JobID) { self.job = job }

    public struct Answer: Codable, Hashable, Sendable {
        /// If not, the job was cancelled and the script must not run, or go on.
        public var mayRun: Bool
        public init(mayRun: Bool) { self.mayRun = mayRun }
    }
}

/// Tells which program the script is, so that its place stays taken for as long as it runs, whatever happens to the
/// connection.
public struct TurnStartedAsk: Ask {
    public static let name = "turn_started"
    public typealias Answer = JobReport
    public var job: JobID
    public var process: Int32
    /// The `inputs` of the turn that weren't the same any more right before the script started.
    public var filesChanged: [FileChange]?

    public init(job: JobID, process: Int32, filesChanged: [FileChange]? = nil) {
        self.job = job
        self.process = process
        self.filesChanged = filesChanged
    }
}

/// Between two frames of a script: gives the place away if another job needs it, and answers when it is back.
public struct TurnCheckpointAsk: Ask {
    public static let name = "turn_checkpoint"
    public typealias Answer = TurnWaitAsk.Answer
    public var job: JobID
    public init(job: JobID) { self.job = job }
}

/// Answers when somebody cancels the turn, or when it has ended.
public struct TurnCancelledAsk: Ask {
    public static let name = "turn_cancelled"
    public typealias Answer = TurnWaitAsk.Answer
    public var job: JobID
    public init(job: JobID) { self.job = job }
}

public struct TurnEndAsk: Ask {
    public static let name = "turn_end"
    public typealias Answer = JobReport
    public var job: JobID
    /// What the script returned.
    public var exitCode: Int32
    /// As in `turn_started`, for a script that ended before that was sent.
    public var filesChanged: [FileChange]?

    public init(job: JobID, exitCode: Int32, filesChanged: [FileChange]? = nil) {
        self.job = job
        self.exitCode = exitCode
        self.filesChanged = filesChanged
    }
}
