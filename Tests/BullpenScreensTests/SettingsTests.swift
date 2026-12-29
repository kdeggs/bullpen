import BullpenProtocol
import Foundation
import Testing

@testable import BullpenScreens

@Suite("Settings") @MainActor
struct SettingsTests {
    @Test("A change goes to the service, and what it refuses stays as it was, with the reason")
    func change() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        #expect(queue.settings.isEmpty, "nobody looks at them")
        queue.screen = .settings
        await queue.look()
        #expect(queue.settings.count == 11 && queue.settings["gpu-jobs"]?.value == "1")
        await queue.set("gpu-jobs", to: "2")
        #expect(queue.settings["gpu-jobs"]?.value == "2" && queue.settings.count == 11)
        service.state.withLock { $0.refusal = Problem(.badRequest, "gpu-jobs takes a number from 1 to 8") }
        await queue.set("gpu-jobs", to: "9")
        #expect(queue.settings["gpu-jobs"]?.value == "2")
        #expect(queue.problem == "gpu-jobs takes a number from 1 to 8")
    }

    @Test(
        "Steps go up and down on a grid, and stop at the ends",
        arguments: [
            ("gpu-jobs", "1", "2", nil), ("gpu-jobs", "8", nil, "7"), ("memory-free", "8GB", "9GB", "7GB"),
            ("memory-free", "8.5GB", "9GB", "8GB"), ("memory-free", "0GB", "1GB", nil),
            ("disk-free", "55GB", "60GB", "50GB"), ("quick-job", "5m", "6m", "4m"),
            ("quick-job", "90s", "2m", "1m"),
            ("quick-job", "1h", "61m", "59m"), ("quick-share", "0s", "1m", nil),
        ] as [(String, String, String?, String?)])
    func steps(_ name: String, _ value: String, _ up: String?, _ down: String?) {
        let kind: NumberSetting =
            switch name {
            case "gpu-jobs": .count(name, in: 1...8)
            case "memory-free": .gigabytes(name, step: 1, 1024)
            case "disk-free": .gigabytes(name, step: 10, 1000)
            case "quick-job": .minutes(name, in: 1...1440)
            default: .minutes(name, in: 0...60)
            }
        #expect(kind.next(after: value, up: true) == up)
        #expect(kind.next(after: value, up: false) == down)
    }

    @Test("Each kind of notification is on until somebody turns it off")
    func notifications() throws {
        let defaults = try #require(UserDefaults(suiteName: "bullpen-\(UUID().uuidString)"))
        #expect(News.Kind.allCases.allSatisfy { Notifications.isOn($0, in: defaults) })
        defaults.set(false, forKey: Notifications.key(.finished))
        #expect(!Notifications.isOn(.finished, in: defaults) && Notifications.isOn(.needsYou, in: defaults))
    }
}
