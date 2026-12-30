import BullpenCore
import BullpenMac
import Foundation
import Synchronization

/// What the queue needs to know about the Mac at one moment.
public struct MacReading: Sendable {
    public var totalMemory: Int64
    public var freeMemory: Int64
    /// Renders that Bullpen didn't start and that use the GPU, by name.
    public var outsideGPUJobs: [String]
    /// Anything that keeps every job from starting right now, apart from what the settings say.
    public var hold: MacHold?
    /// `nil` on a Mac without a battery.
    public var power: PowerState?
    /// How long nobody has touched the Mac, if macOS says.
    public var idleSeconds: Double?
    /// Whether macOS slows the Mac down to cool it.
    public var isHot = false
    /// Whether macOS itself says that memory runs low. A lot of memory in use is no problem yet.
    public var isShortOfMemory = false
    /// When the GPU was reset, as far as macOS still has reports.
    public var gpuResets: [Date]
    /// The memory of each program that was asked about, with everything it started.
    public var memory: [ProcessIdentity: Int64]
    /// Programs from before a restart that are still running.
    public var stillRunning: Set<ProcessIdentity>

    public init(
        totalMemory: Int64, freeMemory: Int64, outsideGPUJobs: [String] = [], hold: MacHold? = nil,
        memory: [ProcessIdentity: Int64] = [:], stillRunning: Set<ProcessIdentity> = [],
        power: PowerState? = nil, idleSeconds: Double? = nil, gpuResets: [Date] = []
    ) {
        self.totalMemory = totalMemory
        self.freeMemory = freeMemory
        self.outsideGPUJobs = outsideGPUJobs
        self.hold = hold
        self.memory = memory
        self.stillRunning = stillRunning
        self.power = power
        self.idleSeconds = idleSeconds
        self.gpuResets = gpuResets
    }
}

public protocol MacReader: Sendable {
    /// `nil` when the Mac can't be read. Then nothing starts.
    ///
    /// - Parameters:
    ///   - ours: Programs that belong to jobs now.
    ///   - leftOver: Programs that belonged to jobs before the service restarted.
    func read(ours: Set<ProcessIdentity>, leftOver: Set<ProcessIdentity>) async -> MacReading?
    /// Free space on the drive with this folder, as far as it is known. Never waits for the drive.
    func freeSpace(at folder: String) -> Int64?
    /// `nil` if it can't be read.
    var gpuCores: Int? { get }
}
extension MacReader {
    public var gpuCores: Int? { nil }
}

/// Reads the Mac this runs on. It only looks.
public struct ThisMac: MacReader {
    public var gpuCores: Int? {
        #if DEBUG
            if let cores = ProcessInfo.processInfo.environment["BULLPEN_TEST_GPU_CORES"] { return Int(cores) }
        #endif
        return Machine.gpuCores
    }
    private let drives = FreeSpace()
    private let gpu = GPUHistory()
    private let resets = GPUResetWatch()

    public init() {}

    public func read(ours: Set<ProcessIdentity>, leftOver: Set<ProcessIdentity>) async -> MacReading? {
        guard let memory = FreeMemory.now(), let processes = ProcessTable.now() else { return nil }
        var reading = Self.reading(
            of: processes, memory: (memory.total, memory.free), ours: ours, leftOver: leftOver,
            heavyOnGPU: gpu.heavy())
        reading.power = PowerState.now()
        reading.idleSeconds = IdleTime.now()
        reading.gpuResets = resets.resets()
        reading.isShortOfMemory = Self.isShortOfMemory()
        reading.isHot = [.serious, .critical].contains(ProcessInfo.processInfo.thermalState)
        return reading
    }

    /// 1 is normal, 2 a warning and 4 critical.
    private static func isShortOfMemory() -> Bool {
        var (level, size) = (Int32(0), MemoryLayout<Int32>.size)
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 && level >= 2
    }

    static func reading(
        of processes: ProcessTable, memory: (total: Int64, free: Int64), ours: Set<ProcessIdentity>,
        leftOver: Set<ProcessIdentity>, heavyOnGPU: Set<Int32> = []
    ) -> MacReading {
        let running = ours.filter(processes.isRunning)
        let stillRunning = leftOver.filter(processes.isRunning)
        // A program that outlived the service is Bullpen's own, so it isn't counted a second time as someone else's.
        let outside = OutsideRenders.find(
            in: processes, ours: running.union(stillRunning).map(\.pid), heavyOnGPU: heavyOnGPU)
        var reading = MacReading(
            totalMemory: memory.total, freeMemory: memory.free,
            outsideGPUJobs: outside.filter(\.isGPUJob).map(\.name), stillRunning: stillRunning)
        for program in running { reading.memory[program] = processes.memory(of: program.pid) }
        return reading
    }

    public func freeSpace(at folder: String) -> Int64? { drives.now(at: folder) }
}

/// Remembers how busy each program kept the GPU for the last minute or so.
private final class GPUHistory: Sendable {
    private let readings = Mutex<[(at: ContinuousClock.Instant, use: GPUUse)]>([])

    /// Programs that have used most of the GPU for a minute.
    func heavy() -> Set<Int32> {
        readings.withLock { readings in
            let now = ContinuousClock.now
            // Shorter stretches come out uneven.
            if readings.last.map({ now - $0.at >= .seconds(10) }) ?? true, let use = GPUUse.now() {
                readings.append((now, use))
                readings.removeAll { now - $0.at > .seconds(100) }
            }
            return GPUUse.heavy(in: readings.map(\.use))
        }
    }
}

/// Remembers how much space each drive has, and looks again in the background. A network drive may take forever to
/// answer, and nothing else may wait for it.
private final class FreeSpace: Sendable {
    private struct Known {
        var bytes: Int64?
        var readAt: ContinuousClock.Instant?
        var isReading = false
    }
    private let known = Mutex<[String: Known]>([:])

    func now(at folder: String) -> Int64? {
        let (bytes, isOld) = known.withLock { known in
            var one = known[folder] ?? Known()
            let isOld = !one.isReading && one.readAt.map { .now - $0 > .seconds(5) } ?? true
            if isOld { one.isReading = true }
            known[folder] = one
            return (one.bytes, isOld)
        }
        if isOld {
            Thread.detachNewThread { [self] in
                let bytes = Self.read(folder)
                known.withLock { $0[folder] = Known(bytes: bytes, readAt: .now) }
            }
        }
        return bytes
    }

    /// Asks the closest folder that exists. `nil` for a drive that isn't connected.
    private static func read(_ folder: String) -> Int64? {
        var url = URL(filePath: folder).standardizedFileURL
        var info = statfs()
        while statfs(url.path(percentEncoded: false), &info) != 0 {
            guard errno == ENOENT, url.pathComponents.count > 1 else { return nil }
            url.deleteLastPathComponent()
        }
        guard url.path(percentEncoded: false).trimmingCharacters(in: ["/"]) != "Volumes" else { return nil }
        let free = Int64(clamping: info.f_bavail).multipliedReportingOverflow(by: Int64(info.f_bsize))
        return free.overflow ? .max : free.partialValue
    }
}
