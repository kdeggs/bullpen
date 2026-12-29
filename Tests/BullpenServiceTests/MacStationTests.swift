import BullpenCore
import BullpenMac
import Foundation
import Testing

@testable import BullpenService

@Suite("Reading the Mac", .timeLimit(.minutes(1)))
struct MacStationTests {
    @Test("Every reading is kept for five minutes, and asking twice in a moment is one reading")
    func history() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let macmon = folder.appending(path: "macmon")
        let line = #"{"gpu_freq_mhz":1200,"gpu_active_ratio":0.97,"cpu_active_ratio":0.1,"sys_power":90.5}"#
        try Data("#!/bin/sh\necho '\(line)'\n".utf8).write(to: macmon)
        chmod(macmon.path, 0o755)
        let station = MacStation(macmon: macmon.path)
        #expect(await station.recent().isEmpty)
        await station.look()
        #expect(await station.report()?.gpuPercent == 97)
        let history = await station.recent()
        #expect(history.map(\.gpuPercent) == [97] && history.first?.systemWatts == 90.5)
        #expect(history.first?.memoryUsedBytes == nil, "it didn't say")
        #expect(await station.recent(now: Date().addingTimeInterval(301)).isEmpty)
    }

    @Test("The programs that use the most come with how busy they are, also the first time")
    func programs() async throws {
        let station = MacStation(macmon: nil)
        let me = try #require(ProcessTable.identity(of: getpid()))
        let found = try #require(await station.programs(owned: [(me, "Opening shot", 7)]))
        #expect(found.count <= 12 && found.allSatisfy { $0.cpuPercent != nil })
        // A second client right after the first one also gets numbers over a whole second.
        let start = ContinuousClock.now
        for _ in 0..<3 { #expect(await station.programs(owned: [])?.contains { $0.job != nil } == false) }
        #expect(ContinuousClock.now - start < .seconds(30))
    }
}
