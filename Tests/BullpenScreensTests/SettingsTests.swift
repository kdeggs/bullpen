import BullpenCore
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
        #expect(!queue.settings.isEmpty, "there already when somebody opens them")
        queue.screen = .settings
        await queue.look()
        #expect(queue.settings.count == 16 && queue.settings["gpu-jobs"]?.value == "1")
        await queue.set("gpu-jobs", to: "2")
        #expect(queue.settings["gpu-jobs"]?.value == "2" && queue.settings.count == 16)
        #expect(queue.problem == nil, "whoever sits at the app is the owner")
        service.state.withLock { $0.refusal = Problem(.badRequest, "gpu-jobs takes 1 or 2") }
        await queue.set("gpu-jobs", to: "9")
        #expect(queue.settings["gpu-jobs"]?.value == "2")
        var mac = MacReport(system: "", memoryTotalBytes: 1, memoryAvailableBytes: 1)
        #expect(
            SettingsScreen.gpuWords(mac, most: 2) == "Up to 2 can share the GPU, but each one gets slower")
        mac.gpuResetAt = Date()
        #expect(SettingsScreen.gpuWords(mac, most: 2).contains(". The last GPU reset was "))
        #expect(SettingsScreen.priceOfMore(resetWait: "2m").contains("waits 2 min and goes back to one"))
        #expect(SettingsScreen.priceOfMore(resetWait: "off").contains("then goes back to one"))
        #expect(queue.problem == "gpu-jobs takes 1 or 2")
    }

    @Test(
        "Steps go up and down on a grid, and stop at the ends",
        arguments: [
            ("gpu-jobs", "1", "2", nil), ("gpu-jobs", "2", nil, "1"), ("memory-free", "8GB", "9GB", "7GB"),
            ("memory-free", "8.5GB", "9GB", "8GB"), ("memory-free", "2GB", "3GB", nil),
            ("memory-free", "2.5GB", "3GB", "2GB"),
            ("disk-free", "55GB", "60GB", "50GB"), ("quick-job", "5m", "6m", "4m"),
            ("quick-job", "90s", "2m", "1m"),
            ("quick-job", "1h", "61m", "59m"), ("quick-job", "30s", "1m", nil), ("gpu-jobs", "3", nil, "2"),
            ("quick-share", "0s", "1m", nil),
        ] as [(String, String, String?, String?)])
    func steps(_ name: String, _ value: String, _ up: String?, _ down: String?) {
        let kind: NumberSetting =
            switch name {
            case "gpu-jobs": .count(name, in: 1...2)
            case "memory-free": .gigabytes(name, from: Limits.leastMemoryToKeepFree, step: 1, 1024)
            case "disk-free": .gigabytes(name, step: 10, 1000)
            case "quick-job": .minutes(name, in: 1...1440)
            default: .minutes(name, in: 0...60)
            }
        let small = NumberSetting.gigabytes(
            "memory-free", from: Limits.leastMemoryToKeepFree, to: 6 << 30, step: 1, 1024)
        #expect(small.next(after: "5GB", up: true) == "6GB" && small.next(after: "6GB", up: true) == nil)
        #expect(kind.next(after: value, up: true) == up)
        #expect(kind.next(after: value, up: false) == down)
    }

    @Test("VoiceOver says the unit of a number in full")
    func spokenNumbers() {
        let minutes = NumberSetting.minutes("quick-job", in: 1...60)
        #expect(minutes.spoken("5m") == "5 minutes" && minutes.spoken("1m") == "1 minute")
        #expect(minutes.spoken("off") == nil, "the service has a word for it")
        #expect(NumberSetting.gigabytes("memory-free", step: 1, 1024).spoken("8GB") == "8 GB")
        #expect(NumberSetting.count("retries", in: 0...20).spoken("0") == "0")
    }

    @Test("A plug-in is added as the owner after a look at it, and what the service refuses is shown")
    func plugins() async throws {
        let service = try busyQueue()
        service.state.withLock { $0.plugins = [PretendService.sample] }
        let queue = Queue(service)
        queue.screen = .settings
        await queue.look()
        #expect(queue.plugins.map(\.version) == ["1.0"])
        let found = try #require(await queue.look(atPlugin: "/tmp/sample"))
        #expect(service.state.withLock { $0.changes }.isEmpty, "looking changes nothing")
        let ask = PluginsBox.Ask.add(
            try #require(found.plugin), from: "/tmp/sample", replacing: found.replaced)
        #expect(ask.title == "Replace Sample 1.0 with 1.1?" && ask.action == "Replace plug-in")
        #expect(
            ask.detail.contains("a program that runs on this Mac") && ask.detail.contains("/tmp/sample"))
        await queue.add(
            plugin: "/tmp/sample", replaces: found.replaced != nil, expects: try #require(found.plugin))
        #expect(queue.plugins.map(\.version) == ["1.1"])
        await queue.remove(plugin: "Sample")
        #expect(queue.plugins.isEmpty)
        #expect(
            service.state.withLock { $0.changes } == [
                "add plug-in /tmp/sample, replacing", "remove plug-in Sample",
            ])
        service.state.withLock { $0.refusal = Problem(.badRequest, "plugin.json has no name") }
        #expect(await queue.look(atPlugin: "/tmp/sample") == nil)
        #expect(queue.problem == "plugin.json has no name")
    }

    @Test("A command that a plug-in takes gets the fields of a render, and keeps them after a job was added")
    func pluginCommand() async throws {
        let service = try busyQueue()
        service.state.withLock { $0.plugins = [PretendService.sample] }
        let queue = Queue(service)
        queue.screen = .new
        await queue.look()
        (queue.draft.source, queue.draft.directory) = (.command, "/tmp")
        queue.draft.command = "/opt/bin/Sampler shot.json"
        #expect(queue.draft.hasFrames && queue.draft.plugin?.name == "Sample")
        queue.draft.command = "other shot.json"
        #expect(!queue.draft.hasFrames)
        queue.draft.command = "sampler shot.json"
        await queue.add()
        #expect(queue.draft.command.isEmpty && queue.draft.plugins.count == 1)
    }

    @Test("Each kind of notification is on until somebody turns it off")
    func notifications() {
        #expect(Notifications.isOn(nil) && Notifications.isOn(true) && !Notifications.isOn(false))
        #expect(Set(News.Kind.allCases.map(Notifications.key)).count == News.Kind.allCases.count)
    }

    @Test("A guide with changes says when it is from another version, because nothing updates it")
    func editedGuide() {
        #expect(AgentsBox.words(.edited, isFromAnotherVersion: false) == "Guide edited")
        #expect(
            AgentsBox.words(.edited, isFromAnotherVersion: true)
                == "Guide edited, from another version of Bullpen")
    }
}
