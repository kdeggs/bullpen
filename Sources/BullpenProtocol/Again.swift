import BullpenCore
import Foundation

extension JobReport {
    /// What a job was added with, to fill in a form or a command for another one like it.
    ///
    /// Its note and the leave to replace frames aren't part of it. The note is about the earlier result, and nobody has
    /// said yet that the frames of that one may go.
    public struct Again: Codable, Hashable, Sendable {
        public var command: [String]
        public var directory: String
        /// Everything else, the way it is typed. What Bullpen has worked out from the command is left out.
        public var options: JobOptions
        /// The names of the variables that the sender passed on. Their values never leave the service.
        public var variables: [String]?
        /// The files that the sender named with `--input`. Those in the command are found again.
        public var inputs: [String]?
        /// Only the jobs that haven't ended.
        public var waitsFor: [JobID]?
        /// With the next version number, if the frames of this job are in its folder, or will be.
        public var nextFolder: String?
        /// The same for the copies of its frames, if it has a folder for them. Never the same folder as `nextFolder`.
        public var nextCopies: String?
        /// Whether the job hasn't ended and saves frames, so that another one can get in its way in the same folder.
        public var isSavingFrames: Bool?
        /// A free folder beside the scene, if the job hasn't ended and its own folder isn't known yet.
        public var otherFolder: String?

        public init(command: [String], directory: String, options: JobOptions = JobOptions()) {
            self.command = command
            self.directory = directory
            self.options = options
        }

        /// The options that another job starts from if it saves to this folder. Its copies have the same names as those of
        /// this job, so with a new folder for the frames they get a new one as well.
        public func options(savingTo folder: String?) -> JobOptions {
            func place(_ path: String) -> [String] { URL(filePath: path).standardized.pathComponents }
            var options = options
            guard let folder, options.to.map({ place($0) != place(folder) }) ?? true, let copies = nextCopies
            else { return options }
            // Somebody may have chosen the very folder that was meant for the copies.
            options.copyTo = place(copies) == place(folder) ? nextFolder ?? copies : copies
            return options
        }

        /// A job like this one, without its options yet. The service adds the variables.
        ///
        /// - Parameter words: The command, if it isn't the same one. As long as its program is, the service looks for that
        ///   in the same places as before.
        public func ask(
            like job: JobID, _ words: [String]? = nil, in directory: String? = nil, path: String,
            sender: Sender
        ) -> AddAsk {
            var words = words ?? command
            if words.first != command.first { words = CommandLineText.found(words, path: path) }
            let isSameProgram = words.first == command.first
            var ask = AddAsk(
                command: words, directory: directory ?? self.directory,
                environment: isSameProgram ? [:] : ["PATH": path], sender: sender)
            if words.contains(where: { $0.contains("{frame") }) { ask.frameCommand = words }
            ask.like = job
            return ask
        }
    }
}

extension JobOptions {
    /// What has to be typed on top of `others` to get these. `nil` if that isn't enough, because most options can't be
    /// taken back.
    public func changes(from others: JobOptions) -> JobOptions? {
        var wanted = self
        if then == nil, others.then != nil { wanted.then = "" }
        if priority == nil, others.priority != nil { wanted.priority = Placement.automatic.description }
        var changes = wanted
        func leaveOut<Value: Equatable>(_ option: WritableKeyPath<JobOptions, Value?>) {
            if wanted[keyPath: option] == others[keyPath: option] { changes[keyPath: option] = nil }
        }
        for option in [\.command, \.name, \.to, \.frames, \.testFrames, \.firstFrames, \.copyTo, \.then]
            as [WritableKeyPath<JobOptions, String?>]
        {
            leaveOut(option)
        }
        for option in [\.priority, \.estimate, \.memory, \.note] as [WritableKeyPath<JobOptions, String?>] {
            leaveOut(option)
        }
        for option in [\.restInBackground, \.noPauses, \.replace] as [WritableKeyPath<JobOptions, Bool?>] {
            leaveOut(option)
        }
        leaveOut(\.every)
        if (wanted.cpu, wanted.gpu) == (others.cpu, others.gpu) { (changes.cpu, changes.gpu) = (nil, nil) }
        return changes.over(others) == wanted ? changes : nil
    }
}
