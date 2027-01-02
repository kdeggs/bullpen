import BullpenCore
import BullpenProtocol
import Foundation

/// How this Mac is shared. The owner can change every value at any time.
public struct Settings: Hashable, Sendable {
    /// What happens to jobs while somebody works on the Mac.
    public enum WhileInUse: String, Hashable, Sendable, CaseIterable {
        case noLimits = "no-limits"
        case oneJob = "one-job"
        case pause
    }

    /// The part of the day in which long renders may run, in minutes since midnight. It can go past midnight.
    public struct Hours: Hashable, Sendable {
        public var start: Int
        public var end: Int

        public func contains(minute: Int) -> Bool {
            start <= end ? (start..<end).contains(minute) : minute >= start || minute < end
        }

        func contains(_ date: Date, _ calendar: Calendar = .current) -> Bool {
            let time = calendar.dateComponents([.hour, .minute], from: date)
            return contains(minute: (time.hour ?? 0) * 60 + (time.minute ?? 0))
        }

        /// The next time they begin or end.
        func nextChange(after date: Date, _ calendar: Calendar = .current) -> Date {
            [start, end].compactMap { minute in
                calendar.nextDate(
                    after: date, matching: DateComponents(hour: minute / 60, minute: minute % 60, second: 0),
                    matchingPolicy: .nextTime)
            }.min() ?? .distantFuture
        }
    }

    /// Where the frames of a job go that names no folder.
    public enum Place: Hashable, Sendable {
        /// Where the scene saves them. A command for one frame has none, so it needs a folder.
        case scene
        /// In `Renders`, next to the scene or in the folder of the job.
        case project
        case folder(String)
    }
    /// How the folder of such a job is called.
    public enum FolderName: String, Hashable, Sendable, CaseIterable {
        case name
        case date = "name-date"
        /// With the next number that is free, such as `opening_v003`.
        case version = "name-version"
    }

    public var place = Place.scene
    public var folderName = FolderName.name
    public var limits = Limits()
    public var order = LineOrder.automatic
    public var whileInUse = WhileInUse.oneJob
    public var retries = 3
    /// On battery at or below this percentage, nothing renders.
    public var battery: Int? = 20
    public var hours: Hours?
    /// Whether frames that the checks find something wrong with render again by themselves, once.
    public var rerendersFlagged = false
    /// Of this Mac. It isn't a setting, but it limits one.
    var totalMemory: Int64?
    /// How long versions stay that newer frames have replaced. `nil` keeps them until somebody moves them away.
    public var keepsReplacedDays: Int?
    /// After a GPU reset, nothing starts for this many seconds.
    public var resetWait: Double = 2 * 60
    /// Whether Bullpen asks GitHub once a day for a new version. Never before the owner has said yes.
    public var looksForUpdates = false

    public init() {}

    /// A render is long above this, or without an estimate.
    static let longRender: Double = 60 * 60
    /// Somebody counts as using the Mac until nobody has touched it for this long.
    static let inUse: Double = 5 * 60
}

// MARK: - Where frames go

extension Settings {
    /// The folder that holds the folders of jobs. `nil` if the scene says where its frames go.
    ///
    /// - Parameter project: The folder of the scene, or the one that the job runs in.
    func home(project: String) -> String? {
        switch place {
        case .scene: nil
        case .project: (project as NSString).appendingPathComponent("Renders")
        case .folder(let path): path
        }
    }

    /// The name of a job as a folder can have it.
    static func folderName(for name: String) -> String {
        // A slash or a colon would mean another folder, and a dot in front hides it.
        let clean = String(name.map { "/:".contains($0) || $0.isNewline ? "-" : $0 }.drop { $0 == "." })
        return clean.allSatisfy(\.isWhitespace) ? "render" : clean
    }

    /// - Parameter taken: What is in that folder already, and what other jobs will make there.
    func folder(
        for name: String, in home: String, taken: Set<String>, now: Date, _ calendar: Calendar = .current
    )
        -> String
    {
        let name = Self.folderName(for: name)
        let folder: String
        switch folderName {
        case .name: folder = name
        case .date:
            let day = calendar.dateComponents([.year, .month, .day], from: now)
            func two(_ number: Int?) -> String { String(format: "%02d", number ?? 0) }
            folder = "\(name)_\(day.year ?? 0)-\(two(day.month))-\(two(day.day))"
        case .version: folder = FolderVersion.next(of: name, taken: taken)
        }
        return (home as NSString).appendingPathComponent(folder)
    }
}

/// Folders with a number at the end, such as `opening_v007`.
enum FolderVersion {
    /// A longer number is a date, such as 20300115, or one that nobody counts from.
    private static func number(_ digits: Substring) -> Int? {
        guard 1...5 ~= digits.count, digits.allSatisfy(("0"..."9").contains) else { return nil }
        return Int(digits)
    }

    /// The name without its version, if it has one.
    static func base(of folder: String) -> String {
        guard let mark = folder.range(of: "_v", options: [.backwards, .caseInsensitive]),
            mark.lowerBound > folder.startIndex, number(folder[mark.upperBound...]) != nil
        else { return folder }
        return String(folder[..<mark.lowerBound])
    }

    /// - Parameter taken: What is beside it already, and what jobs will make there.
    static func next(of name: String, taken: Set<String>) -> String {
        let last =
            taken.compactMap { other -> Int? in
                guard other.lowercased().hasPrefix(name.lowercased() + "_v") else { return nil }
                return number(other.dropFirst(name.count + 2))
            }.max() ?? 0
        func version(_ number: Int) -> String { "\(name)_v\(String(format: "%03d", number))" }
        // After 99999, the numbers are too long to be found above, and their folders can be there all the same.
        let used = Set(taken.map { $0.lowercased() })
        var next = last + 1
        while used.contains(version(next).lowercased()) { next += 1 }
        return version(next)
    }

    /// The names of the folders in this one that jobs save their frames in.
    static func folders(of jobs: [JobRecord], in home: String) -> [String] {
        names(of: jobs.flatMap { [$0.request.folder, $0.request.copyTo] }.compactMap(\.self), in: home)
    }
    /// The names of those folders that are in this one.
    static func names(of folders: [String], in home: String) -> [String] {
        // However somebody has typed it. Most drives make no difference between capitals and small letters.
        func place(_ folder: String) -> String {
            let path = ((folder as NSString).appendingPathComponent("x") as NSString)
                .deletingLastPathComponent
                .lowercased()
            return path.hasPrefix("/private/") ? String(path.dropFirst(8)) : path
        }
        let whole = place(home)
        return folders.map { $0 as NSString }.filter { place($0.deletingLastPathComponent) == whole }
            .map(\.lastPathComponent)
    }
}

/// The place that the owner has chosen for the frames of a job that names no folder.
struct UsualPlace: Sendable {
    var settings: Settings
    var home: String
    var name: String
    /// What is in the folder already.
    var found: Set<String>

    /// Two jobs that are added at the same moment get different versions if nothing comes between this and the moment
    /// that the job is in the queue.
    func folder(beside jobs: [JobRecord], now: Date) -> String {
        let taken = FolderVersion.folders(of: jobs, in: home)
        return settings.folder(for: name, in: home, taken: found.union(taken), now: now)
    }
}

// MARK: - What they mean right now

extension Settings {
    private func isInUse(_ reading: MacReading) -> Bool {
        reading.idleSeconds.map { $0 < Self.inUse } ?? false
    }

    static let mostGPUJobs = forTests("BULLPEN_TEST_GPU_JOBS") ?? Limits.mostGraphicsJobs
    static let leastMemoryToKeepFree =
        forTests("BULLPEN_TEST_LEAST_MEMORY").map(Int64.init) ?? Limits.leastMemoryToKeepFree
    static let seesOutsideRenders = forTests("BULLPEN_TEST_OUTSIDE_RENDERS") != 0
    /// Tests of the whole service go further than an owner can, so that nothing else on this Mac holds them up.
    private static func forTests(_ name: String) -> Int? {
        #if DEBUG
            return ProcessInfo.processInfo.environment[name].flatMap { Int($0) }
        #else
            return nil
        #endif
    }

    /// Keeps every job from starting, and pauses those that render after their frame.
    func hold(_ reading: MacReading) -> MacHold? {
        if let hold = reading.hold { return hold }
        if let power = reading.power, power.isOnBattery, let percent = power.percent, let battery,
            percent <= battery
        {
            return .battery(percent: percent)
        }
        return whileInUse == .pause && isInUse(reading) ? .someoneIsUsingIt : nil
    }

    func isOneAtATime(_ reading: MacReading) -> Bool { whileInUse == .oneJob && isInUse(reading) }
}

// MARK: - By name

extension Settings {
    /// One setting as people and scripts change it.
    struct Key: Sendable {
        var name: String
        var title: String
        /// What can be typed, for a message about a wrong value.
        var hint: String
        /// The value the way it is typed.
        var typed: @Sendable (Settings) -> String
        /// The value the way it reads in a sentence.
        var shown: @Sendable (Settings) -> String
        /// Returns `false` if the text means nothing here.
        var set: @Sendable (inout Settings, String) -> Bool
    }

    static let keys: [Key] = [
        Key(
            name: "gpu-jobs", title: "GPU jobs at once", hint: "1 or 2",
            typed: { "\($0.limits.graphicsJobs)" }, shown: { "\($0.limits.graphicsJobs)" },
            set: { settings, text in
                guard let number = Int(text), 1...mostGPUJobs ~= number else { return false }
                settings.limits.graphicsJobs = number
                return true
            }),
        Key(
            name: "memory-free", title: "Free memory to keep",
            hint: "at least 2GB, and up to three quarters of this Mac's memory",
            typed: { TypedAmount.text($0.limits.memoryToKeepFree, step: 1024) },
            shown: { Words.memory($0.limits.memoryToKeepFree) },
            set: { settings, text in
                guard let bytes = TypedAmount.bytes(text, step: 1024), bytes >= leastMemoryToKeepFree,
                    settings.totalMemory.map({ bytes <= Limits.mostMemoryToKeepFree(total: $0) }) ?? true
                else { return false }
                settings.limits.memoryToKeepFree = bytes
                return true
            }),
        Key(
            name: "disk-free", title: "Free disk space to keep", hint: "an amount such as 50GB",
            typed: { TypedAmount.text($0.limits.lowestDiskSpace, step: 1000) },
            shown: { Words.disk($0.limits.lowestDiskSpace) },
            set: { settings, text in
                guard let bytes = TypedAmount.bytes(text, step: 1000) else { return false }
                settings.limits.lowestDiskSpace = bytes
                return true
            }),
        Key(
            name: "in-use", title: "While you use the Mac", hint: "no-limits, one-job or pause",
            typed: { $0.whileInUse.rawValue },
            shown: {
                switch $0.whileInUse {
                case .noLimits: "No limits"
                case .oneJob: "One job at a time"
                case .pause: "Pause between frames"
                }
            },
            set: { settings, text in
                guard let choice = WhileInUse(rawValue: text) else { return false }
                settings.whileInUse = choice
                return true
            }),
        Key(
            name: "hours", title: "Hours for long renders", hint: "off, or a range such as 22:00-07:00",
            typed: { $0.hours.map(Amount.text) ?? "off" },
            shown: {
                $0.hours.map { "\(Amount.text($0)), for renders with over 1 h left or no estimate" }
                    ?? "Any time"
            },
            set: { settings, text in
                if text == "off" {
                    settings.hours = nil
                    return true
                }
                guard let hours = Amount.hours(text) else { return false }
                settings.hours = hours
                return true
            }),
        Key(
            name: "battery", title: "Pause on battery at", hint: "off, or a percentage such as 20%",
            typed: { $0.battery.map { "\($0)%" } ?? "off" },
            shown: { $0.battery.map { "\($0)%" } ?? "Never" },
            set: { settings, text in
                if text == "off" {
                    settings.battery = nil
                    return true
                }
                guard let percent = Int(text.hasSuffix("%") ? String(text.dropLast()) : text),
                    1...100 ~= percent
                else { return false }
                settings.battery = percent
                return true
            }),
        Key(
            name: "retries", title: "Retries for a failed frame", hint: "a number from 0 to 20",
            typed: { "\($0.retries)" }, shown: { "\($0.retries)" },
            set: { settings, text in
                guard let number = Int(text), 0...20 ~= number else { return false }
                settings.retries = number
                return true
            }),
        Key(
            name: "frames-go-to", title: "Frames go to",
            hint: "scene, project, or a folder such as ~/Renders",
            typed: {
                switch $0.place {
                case .scene: "scene"
                case .project: "project"
                case .folder(let path): path
                }
            },
            shown: {
                switch $0.place {
                case .scene: "As set in the scene"
                case .project: "Renders, next to the project"
                case .folder(let path): (path as NSString).abbreviatingWithTildeInPath
                }
            },
            set: { settings, text in
                let path = (text as NSString).expandingTildeInPath
                switch text.lowercased() {
                case "scene": settings.place = .scene
                case "project": settings.place = .project
                case _ where path.hasPrefix("/"):
                    settings.place = .folder((path as NSString).standardizingPath)
                default: return false
                }
                return true
            }),
        Key(
            name: "folder-names", title: "Name of the folder", hint: "name, name-date or name-version",
            typed: { $0.folderName.rawValue },
            shown: {
                switch $0.folderName {
                case .name: "The name of the job"
                case .date: "Name and date"
                case .version: "Name and version"
                }
            },
            set: { settings, text in
                guard let choice = FolderName(rawValue: text) else { return false }
                settings.folderName = choice
                return true
            }),
        Key(
            name: "rerender-flagged", title: "Re-render flagged frames", hint: "on or off",
            typed: { $0.rerendersFlagged ? "on" : "off" }, shown: { $0.rerendersFlagged ? "Once" : "Off" },
            set: { settings, text in
                guard ["on", "off"].contains(text) else { return false }
                settings.rerendersFlagged = text == "on"
                return true
            }),
        Key(
            name: "keep-replaced", title: "Keep previous versions of frames",
            hint: "always, or up to 365d, such as 14d",
            typed: { $0.keepsReplacedDays.map { "\($0)d" } ?? "always" },
            shown: { $0.keepsReplacedDays.map { Words.count($0, "day") } ?? "Always" },
            set: { settings, text in
                if text == "always" {
                    settings.keepsReplacedDays = nil
                    return true
                }
                guard text.hasSuffix("d"), let days = Int(text.dropLast()), 1...365 ~= days else {
                    return false
                }
                settings.keepsReplacedDays = days
                return true
            }),
        Key(
            name: "reset-wait", title: "Wait after a GPU reset", hint: "off, or a time up to 1h, such as 2m",
            typed: { $0.resetWait == 0 ? "off" : Amount.text(seconds: $0.resetWait) },
            shown: { $0.resetWait == 0 ? "Never" : Words.length($0.resetWait) },
            set: { settings, text in
                guard let seconds = text == "off" ? 0 : TypedAmount.seconds(text), 0...3600 ~= seconds else {
                    return false
                }
                settings.resetWait = seconds
                return true
            }),
        Key(
            name: "look-for-updates", title: "Check for updates daily", hint: "on or off",
            typed: { $0.looksForUpdates ? "on" : "off" },
            shown: { $0.looksForUpdates ? "Once a day" : "Off" },
            set: { settings, text in
                guard ["on", "off"].contains(text) else { return false }
                settings.looksForUpdates = text == "on"
                return true
            }),
        Key(
            name: "order", title: "Queue order", hint: "automatic, as-added or manual",
            typed: {
                switch $0.order {
                case .automatic: "automatic"
                case .asAdded: "as-added"
                case .byHand: "manual"
                }
            },
            shown: {
                switch $0.order {
                case .automatic: "Automatic"
                case .asAdded: "As added"
                case .byHand: "Manual"
                }
            },
            set: { settings, text in
                switch text {
                case "automatic": settings.order = .automatic
                case "as-added": settings.order = .asAdded
                case "manual": settings.order = .byHand
                default: return false
                }
                return true
            }),
        Key(
            name: "quick-job", title: "Longest quick job", hint: "a time from 10s to 24h, such as 5m",
            typed: { Amount.text(seconds: $0.limits.quickJob) }, shown: { Words.length($0.limits.quickJob) },
            set: { settings, text in
                guard let seconds = TypedAmount.seconds(text), 10...86_400 ~= seconds else { return false }
                settings.limits.quickJob = seconds
                return true
            }),
        Key(
            name: "quick-share", title: "Quick job time per hour", hint: "a time up to 60m, such as 10m",
            typed: { Amount.text(seconds: $0.limits.quickShare) },
            shown: { Words.length($0.limits.quickShare) },
            set: { settings, text in
                guard let seconds = TypedAmount.seconds(text), 0...3600 ~= seconds else { return false }
                settings.limits.quickShare = seconds
                return true
            }),
    ]

    static func key(_ name: String) throws(Problem) -> Key {
        guard let key = keys.first(where: { $0.name == name }) else {
            throw Problem(
                .badRequest,
                "There is no setting \"\(name)\". To see them all:  bullpen settings"
            )
        }
        return key
    }

    mutating func set(_ name: String, to text: String) throws(Problem) {
        let key = try Self.key(name)
        let text = text.trimmingCharacters(in: .whitespaces)
        // A folder keeps its capitals.
        guard key.set(&self, text.contains("/") ? text : text.lowercased()) else {
            throw Problem(.badRequest, "\(name) takes \(key.hint)")
        }
    }

    /// Reads what was saved. A value that a newer version wrote, and this one doesn't know, stays at the usual one.
    ///
    /// - Parameter totalMemory: Of this Mac, for how much of it to keep free until the owner says so.
    public init(from store: Store, totalMemory: Int64? = nil) throws {
        self.init()
        self.totalMemory = totalMemory
        if let totalMemory {
            limits.memoryToKeepFree = Limits.usualMemoryToKeepFree(total: totalMemory)
        }
        for key in Self.keys {
            if let text = try store.setting(key.name) { _ = key.set(&self, text) }
        }
    }
}

/// Amounts the way settings are typed.
enum Amount {
    static func text(seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        let parts = [(whole / 3600, "h"), (whole / 60 % 60, "m"), (whole % 60, "s")].filter { $0.0 > 0 }
        return parts.isEmpty ? "0s" : parts.map { "\($0.0)\($0.1)" }.joined()
    }

    static func hours(_ text: String) -> Settings.Hours? {
        guard let match = text.wholeMatch(of: /(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})/),
            let numbers = [match.1, match.2, match.3, match.4].map({ Int($0) }) as? [Int],
            numbers[0] < 24, numbers[1] < 60, numbers[2] < 24, numbers[3] < 60
        else { return nil }
        let hours = Settings.Hours(start: numbers[0] * 60 + numbers[1], end: numbers[2] * 60 + numbers[3])
        return hours.start == hours.end ? nil : hours
    }

    static func text(_ hours: Settings.Hours) -> String {
        func time(_ minute: Int) -> String {
            [minute / 60, minute % 60].map { $0 < 10 ? "0\($0)" : "\($0)" }.joined(separator: ":")
        }
        return "\(time(hours.start))-\(time(hours.end))"
    }
}
