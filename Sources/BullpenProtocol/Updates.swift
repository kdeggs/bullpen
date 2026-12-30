import Foundation

/// The number of a release, such as 1.2.0 or 1.2.0-beta.1.
public struct ReleaseVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
    private let numbers: [Int]
    /// What stands after a dash. A version with something there comes before the one without it.
    private let stage: [String]

    /// `nil` if it isn't three numbers. A "v" in front, as in the name of a tag, is left out.
    public init?(_ text: String) {
        let parts = (text.hasPrefix("v") ? String(text.dropFirst()) : text)
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numbers = (parts.first ?? "").split(separator: ".", omittingEmptySubsequences: false).map {
            part in
            1...6 ~= part.count && part.allSatisfy { "0"..."9" ~= $0 } ? Int(part) : nil
        }
        guard numbers.count == 3, !numbers.contains(nil) else { return nil }
        self.numbers = numbers.compactMap(\.self)
        let stage =
            parts.count > 1
            ? parts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init) : []
        guard
            stage.allSatisfy({ part in
                1...20 ~= part.count && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            })
        else { return nil }
        self.stage = stage
    }

    public var description: String {
        numbers.map(String.init).joined(separator: ".")
            + (stage.isEmpty ? "" : "-" + stage.joined(separator: "."))
    }

    public static func < (one: ReleaseVersion, other: ReleaseVersion) -> Bool {
        if one.numbers != other.numbers { return one.numbers.lexicographicallyPrecedes(other.numbers) }
        if one.stage.isEmpty || other.stage.isEmpty { return !one.stage.isEmpty && other.stage.isEmpty }
        for (a, b) in zip(one.stage, other.stage) where a != b {
            switch (Int(a), Int(b)) {
            case (let a?, let b?): return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a < b
            }
        }
        return one.stage.count < other.stage.count
    }
}

/// What there is to know about new versions of Bullpen. With `looks`, `installs` or `calls_off`, that is done first.
public struct UpdatesAsk: Ask {
    public static let name = "updates"
    public typealias Answer = UpdateReport

    /// Asks GitHub now, instead of telling what it said last.
    public var looks: Bool?
    /// The version to install, as it was shown. Only the owner of the Mac decides that.
    public var installs: String?
    /// Stops an update that hasn't begun to install.
    public var callsOff: Bool?
    /// Needed for `installs` and `calls_off`.
    public var sender: Sender?
    /// Why somebody else than the owner wants it. The owner reads it.
    public var why: String?

    public init(
        looks: Bool? = nil, installs: String? = nil, callsOff: Bool? = nil, sender: Sender? = nil,
        why: String? = nil
    ) {
        self.looks = looks
        self.installs = installs
        self.callsOff = callsOff
        self.sender = sender
        self.why = why
    }
}

public struct UpdateReport: Codable, Hashable, Sendable {
    /// A release that is newer than this one.
    public struct Release: Codable, Hashable, Sendable {
        public var version: String
        /// The most important changes, one sentence each.
        public var changes: [String]
        /// Where all of them are.
        public var page: String
        public init(version: String, changes: [String], page: String) {
            (self.version, self.changes, self.page) = (version, changes, page)
        }
    }

    /// How far an update is, or how the last one ended.
    public struct Progress: Codable, Hashable, Sendable {
        /// New states may appear within version 1.
        public struct State: RawRepresentable, Codable, Hashable, Sendable {
            public let rawValue: String
            public init(rawValue: String) { self.rawValue = rawValue }

            public static let downloading = State(rawValue: "downloading")
            /// For frames and commands to end.
            public static let waiting = State(rawValue: "waiting")
            public static let installing = State(rawValue: "installing")
            public static let updated = State(rawValue: "updated")
            /// The new version didn't start, and the one before runs again.
            public static let undone = State(rawValue: "undone")
            /// Nothing was changed. `reason` says why.
            public static let failed = State(rawValue: "failed")
            public static let calledOff = State(rawValue: "called_off")

            public var isUnderWay: Bool { [.downloading, .waiting, .installing].contains(self) }
        }
        public var state: State
        /// The one to install, and the one before.
        public var version: String
        public var from: String
        /// Since when it is like this.
        public var at: Date
        /// What it waits for, such as "Opening shot to finish its frame".
        public var waitsFor: [String]
        public var reason: String?
        /// The renders that paused for it.
        public var paused: [String]

        public init(
            _ state: State, _ version: String, from: String, at: Date, waitsFor: [String] = [],
            reason: String? = nil,
            paused: [String] = []
        ) {
            (self.state, self.version, self.from, self.at) = (state, version, from, at)
            (self.waitsFor, self.reason, self.paused) = (waitsFor, reason, paused)
        }
    }

    /// The version of the service that answers.
    public var version: String
    /// Built on this Mac. Bullpen doesn't replace such a copy.
    public var isBuiltFromSource: Bool
    /// Where the app was that the service was installed from, if it isn't there any more.
    public var movedFrom: String?
    /// The version of the app that the service was installed from, if somebody has put another one in its place since.
    public var appVersion: String?
    /// Then the service can't be brought to its version, because an older one can't read the queue.
    public var hasOlderApp: Bool {
        guard let app = appVersion.flatMap(ReleaseVersion.init), let mine = ReleaseVersion(version) else {
            return false
        }
        return app < mine
    }
    /// Whether the owner wants it to look once a day.
    public var looksDaily: Bool
    /// When GitHub answered last. `nil` if nobody has ever asked it.
    public var lookedAt: Date?
    /// Why the last look didn't work.
    public var problem: String?
    public var newest: Release?
    public var progress: Progress?
    /// Why this account can't install it.
    public var blocked: String?

    public init(
        version: String, isBuiltFromSource: Bool, looksDaily: Bool, lookedAt: Date? = nil,
        problem: String? = nil,
        newest: Release? = nil, progress: Progress? = nil, blocked: String? = nil, movedFrom: String? = nil,
        appVersion: String? = nil
    ) {
        (self.movedFrom, self.appVersion) = (movedFrom, appVersion)
        (self.version, self.isBuiltFromSource, self.looksDaily) = (version, isBuiltFromSource, looksDaily)
        (self.lookedAt, self.problem, self.newest) = (lookedAt, problem, newest)
        (self.progress, self.blocked) = (progress, blocked)
    }
}

extension Reading {
    /// `one`, `one and two`, or `one, two, and three`.
    public static func list(_ words: [String]) -> String {
        words.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }
    /// Whether a render goes on after its frame, so that it pauses for an update and resumes afterwards.
    public static func hasFramesLeft(_ job: JobReport) -> Bool {
        guard let total = job.framesTotal else { return false }
        return total - (job.framesDone ?? 0) > 1
    }
    /// With one period at its end, whoever wrote it.
    public static func sentence(_ words: String) -> String {
        var words = words[...]
        while let last = words.last, last == "." || last.isWhitespace { words.removeLast() }
        return words + "."
    }
    /// What an update waits for, for each job.
    public static func waits(for job: JobReport) -> String {
        job.framesTotal == nil ? "\(job.name) to end" : "\(job.name) to finish its frame"
    }
}
