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

    public var limits = Limits()
    public var order = LineOrder.automatic
    public var whileInUse = WhileInUse.oneJob
    public var retries = 3
    /// On battery at or below this percentage, nothing renders.
    public var battery: Int? = 20
    public var hours: Hours?
    /// Whether frames that the checks find something wrong with render again by themselves, once.
    public var rerendersFlagged = false
    /// How long versions stay that newer frames have replaced. `nil` keeps them until somebody moves them away.
    public var keepsReplacedDays: Int?
    /// After a GPU reset, nothing starts for this many seconds.
    public var resetWait: Double = 2 * 60

    public init() {}

    /// A render is long above this, or without an estimate.
    static let longRender: Double = 60 * 60
    /// Somebody counts as using the Mac until nobody has touched it for this long.
    static let inUse: Double = 5 * 60
}

// MARK: - What they mean right now

extension Settings {
    private func isInUse(_ reading: MacReading) -> Bool {
        reading.idleSeconds.map { $0 < Self.inUse } ?? false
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
            name: "gpu-jobs", title: "GPU jobs at once", hint: "a number from 1 to 8",
            typed: { "\($0.limits.graphicsJobs)" }, shown: { "\($0.limits.graphicsJobs)" },
            set: { settings, text in
                guard let number = Int(text), 1...8 ~= number else { return false }
                settings.limits.graphicsJobs = number
                return true
            }),
        Key(
            name: "memory-free", title: "Free memory to keep", hint: "an amount such as 8GB",
            typed: { TypedAmount.text($0.limits.memoryToKeepFree, step: 1024) },
            shown: { Words.memory($0.limits.memoryToKeepFree) },
            set: { settings, text in
                guard let bytes = TypedAmount.bytes(text, step: 1024) else { return false }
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
            name: "in-use", title: "While using the Mac", hint: "no-limits, one-job or pause",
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
            shown: { $0.hours.map { "\(Amount.text($0)), for renders over 1 h" } ?? "Any time" },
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
            name: "rerender-flagged", title: "Render flagged frames again", hint: "on or off",
            typed: { $0.rerendersFlagged ? "on" : "off" }, shown: { $0.rerendersFlagged ? "Once" : "Off" },
            set: { settings, text in
                guard ["on", "off"].contains(text) else { return false }
                settings.rerendersFlagged = text == "on"
                return true
            }),
        Key(
            name: "keep-replaced", title: "Keep replaced versions of frames",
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
                "There is no setting \"\(name)\". The settings are \(keys.map(\.name).joined(separator: ", "))"
            )
        }
        return key
    }

    mutating func set(_ name: String, to text: String) throws(Problem) {
        let key = try Self.key(name)
        guard key.set(&self, text.trimmingCharacters(in: .whitespaces).lowercased()) else {
            throw Problem(.badRequest, "\(name) takes \(key.hint)")
        }
    }

    /// Reads what was saved. A value that a newer version wrote, and this one doesn't know, stays at the usual one.
    public init(from store: Store) throws {
        self.init()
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
