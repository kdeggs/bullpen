import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("Settings")
struct SettingsTests {
    @Test(
        "Each value is typed one way, reads well, and survives being saved",
        arguments: [
            ("gpu-jobs", "2", "2", "2"), ("memory-free", "12 gb", "12GB", "12 GB"),
            ("disk-free", "1.5TB", "1500GB", "1.5 TB"), ("disk-free", "0GB", "0GB", "0 bytes"),
            ("disk-free", "1234GB", "1234GB", "1.2 TB"), ("memory-free", "12.4GB", "12697.6MB", "12 GB"),
            ("memory-free", "0gb", "0GB", "0 bytes"), ("in-use", "pause", "pause", "Pause between frames"),
            ("hours", "22:00-7:00", "22:00-07:00", "22:00-07:00, for renders over 1 h"),
            ("hours", "off", "off", "Any time"),
            ("battery", "35", "35%", "35%"), ("battery", "off", "off", "Never"), ("retries", "0", "0", "0"),
            ("order", "Manual", "manual", "Manual"), ("quick-job", "1m30s", "1m30s", "2 min"),
            ("quick-share", "0m", "0s", "0 s"),
            ("reset-wait", "3m", "3m", "3 min"), ("reset-wait", "off", "off", "Never"),
        ])
    func values(_ name: String, _ typed: String, _ saved: String, _ shown: String) throws {
        var settings = Settings()
        try settings.set(name, to: typed)
        let key = try Settings.key(name)
        #expect(key.typed(settings) == saved)
        #expect(key.shown(settings) == shown)
        var again = Settings()
        try again.set(name, to: saved)
        #expect(again == settings)
    }

    @Test("A render that keeps to set hours goes on the next night, also past midnight")
    func endWithinHours() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2027, month: 1, day: day, hour: hour, minute: minute))!
        }
        let night = Settings.Hours(start: 22 * 60, end: 7 * 60)
        #expect(night.end(from: at(4, 23), after: 3600, calendar) == at(5, 0))
        #expect(night.end(from: at(4, 12), after: 3600, calendar) == at(4, 23), "it starts in the evening")
        #expect(night.end(from: at(4, 22), after: 9 * 3600, calendar) == at(5, 7))
        #expect(
            night.end(from: at(5, 6), after: 2 * 3600, calendar) == at(5, 23), "the rest comes in the evening"
        )
        #expect(night.end(from: at(4, 22), after: 20 * 3600, calendar) == at(7, 0))
        let day = Settings.Hours(start: 9 * 60, end: 17 * 60)
        #expect(day.end(from: at(4, 16), after: 2 * 3600, calendar) == at(5, 10))
    }

    @Test(
        "A wrong value or name is refused with what would work, and changes nothing",
        arguments: [
            ("gpu-jobs", "0"), ("gpu-jobs", "many"), ("memory-free", "12"), ("disk-free", "-5GB"),
            ("in-use", "never"),
            ("hours", "25:00-07:00"), ("hours", "7:00-7:00"), ("battery", "101"), ("retries", "-1"),
            ("reset-wait", "2h"),
            ("order", "random"),
            ("quick-job", "5"), ("quick-job", ""), ("quick-job", "99999999999999999h"), ("quick-job", "25h"),
            ("quick-share", "2h"),
        ])
    func refusals(_ name: String, _ typed: String) throws {
        var settings = Settings()
        let problem = #expect(throws: Problem.self) { try settings.set(name, to: typed) }
        #expect(problem?.message == "\(name) takes \(try Settings.key(name).hint)")
        #expect(settings == Settings())
        #expect(throws: Problem.self) { try settings.set("no-such-thing", to: "1") }
    }

    @Test("What was saved is there after a restart, and an unknown value stays at the usual one")
    func saved() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(folder: folder)
        try store.set("gpu-jobs", to: "3")
        try store.set("in-use", to: "from-a-newer-version")
        let settings = try Settings(from: store)
        #expect(settings.limits.graphicsJobs == 3)
        #expect(settings.whileInUse == .oneJob)
    }

    @Test("Hours can go past midnight")
    func hours() {
        let night = Settings.Hours(start: 22 * 60, end: 7 * 60)
        #expect([22 * 60, 0, 6 * 60 + 59].allSatisfy(night.contains))
        #expect(![21 * 60 + 59, 7 * 60, 12 * 60].contains(where: night.contains))
        let day = Settings.Hours(start: 9 * 60, end: 17 * 60)
        #expect(day.contains(minute: 9 * 60) && !day.contains(minute: 17 * 60))
    }

    private func reading(battery: Int? = nil, isOnBattery: Bool = true, idle: Double? = nil) -> MacReading {
        MacReading(
            totalMemory: 1, freeMemory: 1,
            power: battery.map { PowerState(isOnBattery: isOnBattery, percent: $0) },
            idleSeconds: idle)
    }

    @Test("A low battery holds everything, unless the Mac is on power, has none, or the owner turned it off")
    func battery() {
        var settings = Settings()
        #expect(settings.hold(reading(battery: 20)) == .battery(percent: 20))
        #expect(settings.hold(reading(battery: 21)) == nil)
        #expect(settings.hold(reading(battery: 5, isOnBattery: false)) == nil)
        #expect(settings.hold(reading()) == nil)
        settings.battery = nil
        #expect(settings.hold(reading(battery: 1)) == nil)
    }

    @Test("Somebody at the Mac pauses the queue or limits it to one job, as the owner chose")
    func inUse() {
        var settings = Settings()
        #expect(settings.isOneAtATime(reading(idle: 10)) && settings.hold(reading(idle: 10)) == nil)
        #expect(!settings.isOneAtATime(reading(idle: 301)) && !settings.isOneAtATime(reading()))
        settings.whileInUse = .pause
        #expect(settings.hold(reading(idle: 10)) == .someoneIsUsingIt)
        #expect(settings.hold(reading(idle: 301)) == nil)
        settings.whileInUse = .noLimits
        #expect(settings.hold(reading(idle: 10)) == nil && !settings.isOneAtATime(reading(idle: 10)))
    }
}
