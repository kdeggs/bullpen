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

    @Test("A file that was saved again is named with both times, and with what the image shows")
    func filesChanged() throws {
        let now = try #require(
            Calendar.current.date(bySettingHour: 22, minute: 0, second: 0, of: Date(timeIntervalSinceNow: 0)))
        func at(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func words(_ state: JobReport.State, _ files: [FileChange], took: Double? = 18) -> [String] {
            let job = pretendJob(1, "Still life", state) {
                ($0.addedAt, $0.framesDone, $0.took) = (at(16), 1, took)
                $0.command = ["blender", "-b", "/a/still.blend", "-P", "look.py"]
                $0.details = .init()
                $0.details?.filesChanged = files
            }
            return Wording.filesChanged(job, now: now).map { [$0.title, $0.text] } ?? []
        }
        let scene = FileChange(file: "/a/still.blend", savedAt: at(11))
        let start =
            "still.blend was saved at \(Reading.time(at(11))), after the job was added at \(Reading.time(at(16)))."
        #expect(
            words(.finished, [scene]) == [
                "The scene was saved again while this job was waiting",
                "\(start) This image was rendered from the newer version.",
            ])
        #expect(
            words(.rendering, [scene], took: nil)[1] == "\(start) The job started with the newer version.")
        // It went on after it had ended, maybe with a later version.
        #expect(words(.finished, [scene], took: nil)[1].hasSuffix("The job started with the newer version."))
        let gone = FileChange(file: "/a/look.py", savedAt: nil)
        #expect(
            words(.failed, [gone]) == [
                "A file was deleted while this job was waiting",
                "look.py was no longer there when the job started.",
            ])
        #expect(
            words(.failed, [gone, scene]) == [
                "The scene was saved again while this job was waiting",
                "\(start) The job started with the newer version. look.py was no longer there when the job started.",
            ])
        func title(_ files: [(String, Date?)]) -> String {
            words(.failed, files.map { FileChange(file: "/a/\($0.0)", savedAt: $0.1) })[0]
        }
        #expect(
            title([("still.blend", nil)]) == "The scene was deleted while this job was waiting")
        // A scene that another one links to isn't the one that the job renders.
        #expect(title([("tree.blend", at(11))]) == "A file was saved again while this job was waiting")
        #expect(
            title([("still.blend", nil), ("look.py", at(11))])
                == "A file was saved again while this job was waiting")
        #expect(
            title([("a.json", at(11)), ("look.py", at(11))])
                == "2 files were saved again while this job was waiting")
        #expect(words(.waiting, []).isEmpty)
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
