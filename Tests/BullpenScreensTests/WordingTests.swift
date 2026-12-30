import AppKit
import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenScreens

@Suite("What the app says")
struct WordingTests {
    @Test(
        "A range in a narrow column says its unit once, unless that could be read as another time",
        arguments: [
            (9900.0, 10800.0, "2 h 45 to 3 h"), (1320, 1560, "22 to 26 min"),
            (3000, 4200, "50 min to 1 h 10 min"),
            (7200, 9000, "2 h to 2 h 30 min"), (7200, 10800, "2 to 3 h"), (40, 40, "40 s"),
        ])
    func ranges(_ least: Double, _ most: Double, _ words: String) {
        #expect(Wording.shortRange(least, most) == words)
    }

    @Test("The history says how a job ended if it didn't complete")
    func ends() {
        let end = Date(timeIntervalSinceNow: -300_000)
        let day = Wording.when(end)
        #expect(Wording.end(pretendJob(1, "shot", .finished) { $0.endedAt = end }) == day)
        #expect(Wording.end(pretendJob(1, "shot", .failed) { $0.endedAt = end }) == "Failed, \(day)")
        #expect(Wording.end(pretendJob(1, "shot", .cancelled) { $0.endedAt = end }) == "Cancelled, \(day)")
    }

    @Test("A wide range leaves room for the name beside it")
    func rowTime() {
        func row(_ least: Double, _ most: Double) -> String {
            Wording.rowTime(TimeLeft(leastSeconds: least, mostSeconds: most, basedOn: .recentFrames))
        }
        #expect(row(9900, 10800) == "2 h 45 to 3 h" && row(1320, 1560) == "22 to 26 min")
        #expect(row(1020, 4140) == "up to 1 h 9 min")
    }

    @Test("The ball stands on its thread everywhere, and warms up within its ends")
    func ball() {
        #expect(Seam.height(0.5) == 10 && Seam.height(0) == 16 && Seam.height(1) == 16)
        #expect(stride(from: 0, to: 10, by: 0.1).allSatisfy { 0...1 ~= WarmingUp.part(at: $0) })
    }

    @Test("Same as macOS takes back what was chosen before") @MainActor
    func theme() {
        let app = NSApplication.shared
        defer { app.appearance = nil }
        Theme.light.apply(to: app)
        #expect(app.appearance?.name == .aqua)
        Theme.system.apply(to: app)
        #expect(app.appearance == nil)
    }

    @Test("What the Mac doesn't have isn't mentioned")
    func missing() {
        var mac = MacReport(system: "macOS 27.1", memoryTotalBytes: 64 << 30, memoryAvailableBytes: 30 << 30)
        #expect(Wording.battery(mac) == nil)
        mac.batteryPercent = 80
        #expect(Wording.battery(mac) == "80%, plugged in")
        mac.isOnBattery = true
        #expect(Wording.battery(mac) == "80%, on battery")
        #expect(Wording.memory(mac) == "34 of 64 GB")
    }

    @Test("When it should be done names a day only if it isn't today, and only once")
    func finish() throws {
        let calendar = Calendar.current
        let now = try #require(calendar.date(from: .init(year: 2027, month: 3, day: 9, hour: 14)))
        func words(_ least: Double, _ most: Double) -> String? {
            var left = TimeLeft(leastSeconds: least, mostSeconds: most, basedOn: .recentFrames)
            (left.earliestFinish, left.latestFinish) = (now + least, now + most)
            return Wording.finish(left, now: now)
        }
        func time(_ seconds: Double) -> String { Reading.time(now + seconds) }
        func times(_ least: Double, _ most: Double) -> String {
            ((now + least)..<(now + most)).formatted(date: .omitted, time: .shortened)
                .replacing(/\s*–\s*/, with: " to ")
        }
        #expect(words(3600, 7200) == times(3600, 7200))
        #expect(words(3600, 3610) == "around \(time(3600))")
        #expect(words(50000, 53600) == "\(times(50000, 53600)) tomorrow")
        #expect(words(150_000, 153_600) == "\(times(150_000, 153_600)) Mar 11")
        #expect(words(7200, 50000) == "\(time(7200)) to tomorrow at \(time(50000))")
        #expect(Wording.finish(TimeLeft(leastSeconds: 1, mostSeconds: 2, basedOn: .submitter)) == nil)
    }
}
