import BullpenMac
import BullpenProtocol
import Foundation

/// Reads how the Mac is doing, when somebody asks. Between questions it costs nothing.
public actor MacStation {
    /// The bundled reader for temperatures, fans and power. Without it, those are left out.
    private let macmon: String?
    private var last: (at: ContinuousClock.Instant, reading: Macmon)?
    /// One reader for everybody who asks at the same moment.
    private var reader: Task<Macmon?, Never>?

    public init(macmon: String?) { self.macmon = macmon }

    public func report() async -> MacReport? {
        guard let memory = FreeMemory.now() else { return nil }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var system = "macOS \(version.majorVersion).\(version.minorVersion)"
        if version.patchVersion > 0 { system += ".\(version.patchVersion)" }
        var report = MacReport(
            system: system, memoryTotalBytes: memory.total, memoryAvailableBytes: memory.free)
        if GPUResetWatch().isBlind { report.areGPUResetsHidden = true }
        report.model = Machine.name
        report.chip = Machine.chip
        let disk = try? URL(filePath: "/System/Volumes/Data")
            .resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        report.diskFreeBytes = disk?.volumeAvailableCapacity.map(Int64.init)
        report.diskTotalBytes = disk?.volumeTotalCapacity.map(Int64.init)
        if let power = PowerState.now() {
            report.batteryPercent = power.percent
            report.isOnBattery = power.isOnBattery
        }
        guard let reading = await reading() else { return report }
        report.gpuPercent = reading.gpuPercent
        report.cpuPercent = reading.cpuPercent
        report.memoryUsedBytes = reading.memoryUsed
        report.gpuTemperature = reading.gpuTemperature
        report.cpuTemperature = reading.cpuTemperature
        report.fans = reading.fans?.map { .init(name: $0.name, rpm: $0.rpm) }
        report.gpuWatts = reading.gpuPower
        report.cpuWatts = reading.cpuPower
        report.systemWatts = reading.systemPower
        return report
    }

    private func reading() async -> Macmon? {
        if let last, ContinuousClock.now - last.at < .seconds(2) { return last.reading }
        if let reader { return await reader.value }
        guard let macmon else { return nil }
        let reader = Task {
            await Self.firstLine(of: macmon, ["pipe", "-s", "1", "-i", "500"]).flatMap { Macmon(line: $0) }
        }
        self.reader = reader
        let reading = await reader.value
        self.reader = nil
        if let reading { last = (.now, reading) }
        return reading
    }

    /// Runs a small program and takes its first line. It gets five seconds.
    static func firstLine(of program: String, _ arguments: [String]) async -> String? {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(filePath: program)
                process.arguments = arguments
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return continuation.resume(returning: nil) }
                let limit = DispatchWorkItem { process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: limit)
                let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
                process.waitUntilExit()
                limit.cancel()
                let line = data.split(separator: UInt8(ascii: "\n")).first
                continuation.resume(returning: line.map { String(decoding: $0, as: UTF8.self) })
            }
        }
    }
}
