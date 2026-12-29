import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation

/// Reads how the Mac is doing, when somebody asks and now and then while something renders. Otherwise it costs nothing.
public actor MacStation {
    /// The bundled reader for temperatures, fans and power. Without it, those are left out.
    private let macmon: String?
    private var last: (at: ContinuousClock.Instant, reading: Macmon)?
    /// One reader for everybody who asks at the same moment.
    private var reader: Task<Macmon?, Never>?

    /// What was read in the last few minutes, oldest first.
    private var history: [MacReport.Sample] = []
    /// The programs at a few moments of the last seconds, oldest first.
    private var tables: [(at: ContinuousClock.Instant, table: ProcessTable)] = []

    public static let historyLength: TimeInterval = 5 * 60
    /// More would only make long answers longer.
    private static let mostPrograms = 12

    public init(macmon: String?) { self.macmon = macmon }

    /// Takes a reading for the history.
    ///
    /// - Returns: The power of the GPU in watts, if this Mac says it.
    @discardableResult
    public func look() async -> Double? { await reading()?.gpuPower }

    public func recent(now: Date = Date()) -> [MacReport.Sample] {
        history.filter { now.timeIntervalSince($0.at) <= Self.historyLength }
    }

    /// The programs that use the most. The first time this takes a second, because it needs two readings.
    public func programs(owned: [(program: ProcessIdentity, name: String, owner: Int)]) async
        -> [MacReport.Program]?
    {
        // Longer ago says little about now.
        tables.removeAll { ContinuousClock.now - $0.at > .seconds(20) }
        if tables.isEmpty {
            guard let first = ProcessTable.now() else { return nil }
            tables.append((.now, first))
        }
        // Over less than a second the numbers jump. That is also so for a second client that asks right after another.
        let least = Duration.seconds(1)
        if let first = tables.first, ContinuousClock.now - first.at < least {
            try? await Task.sleep(for: least - (ContinuousClock.now - first.at))
        }
        guard let table = ProcessTable.now() else { return nil }
        let now = ContinuousClock.now
        guard let earlier = tables.last(where: { now - $0.at >= least }) else { return nil }
        if let last = tables.last, now - last.at >= least { tables.append((now, table)) }
        let seconds = (now - earlier.at) / .seconds(1)
        return ProgramUse.list(in: table, before: (earlier.table, seconds), owned: owned)
            .prefix(Self.mostPrograms).map {
                .init(
                    name: $0.name, app: $0.app, job: $0.owner.map { JobID($0) }, processes: $0.processes,
                    cpuPercent: $0.cpuPercent, memoryBytes: $0.memory)
            }
    }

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
        report.cpuCores = Machine.cpuCores
        report.gpuCores = Machine.gpuCores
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
        if let reading {
            last = (.now, reading)
            note(reading, at: Date())
        }
        return reading
    }

    private func note(_ reading: Macmon, at now: Date) {
        // Somebody may have set the clock back.
        history.removeAll { now.timeIntervalSince($0.at) > Self.historyLength || $0.at > now }
        var sample = MacReport.Sample(at: now)
        sample.gpuPercent = reading.gpuPercent
        sample.cpuPercent = reading.cpuPercent
        sample.memoryUsedBytes = reading.memoryUsed
        sample.gpuWatts = reading.gpuPower
        sample.systemWatts = reading.systemPower
        history.append(sample)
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
