import BullpenCore
import BullpenMac
import Foundation

/// What the queue needs to know about the Mac at one moment.
public struct MacReading: Sendable {
    public var totalMemory: Int64
    public var freeMemory: Int64
    /// Renders that Bullpen didn't start and that use the GPU, by name.
    public var outsideGPUJobs: [String]
    public var hold: MacHold?
    /// The memory of each process group that was asked about.
    public var memory: [pid_t: Int64]
    /// Programs from before a restart that are still running.
    public var stillRunning: Set<ProcessIdentity>
    /// Who leads each group that was asked about.
    public var leaders: [pid_t: ProcessIdentity]

    public init(
        totalMemory: Int64, freeMemory: Int64, outsideGPUJobs: [String] = [], hold: MacHold? = nil,
        memory: [pid_t: Int64] = [:], stillRunning: Set<ProcessIdentity> = [],
        leaders: [pid_t: ProcessIdentity] = [:]
    ) {
        self.totalMemory = totalMemory
        self.freeMemory = freeMemory
        self.outsideGPUJobs = outsideGPUJobs
        self.hold = hold
        self.memory = memory
        self.stillRunning = stillRunning
        self.leaders = leaders
    }
}

public protocol MacReader: Sendable {
    /// `nil` when the Mac can't be read. Then nothing starts.
    func read(ours groups: [pid_t], lookingFor programs: Set<ProcessIdentity>) async -> MacReading?
}

/// Reads the Mac this runs on. It only looks.
public struct ThisMac: MacReader {
    public init() {}

    public func read(ours groups: [pid_t], lookingFor programs: Set<ProcessIdentity>) async -> MacReading? {
        guard let memory = FreeMemory.now(), let processes = ProcessTable.now() else { return nil }
        let left = programs.filter { processes[$0] != nil }
        // A program that outlived the service is Bullpen's own, so it isn't counted a second time as someone else's.
        let ours = groups + left.map(\.pid)
        let outside = OutsideRenders.find(in: processes, ours: ours).filter(\.isGPUJob).map(\.name)
        var reading = MacReading(
            totalMemory: memory.total, freeMemory: memory.free, outsideGPUJobs: outside, stillRunning: left)
        for group in groups {
            reading.memory[group] = processes.memory(ofGroup: group)
            reading.leaders[group] = processes.processes.first { $0.pid == group }?.identity
        }
        return reading
    }
}
