import BullpenCore
import Foundation

/// How this Mac is doing. A value the Mac doesn't have, or doesn't say, is left out.
public struct MacReport: Codable, Hashable, Sendable {
    public struct Fan: Codable, Hashable, Sendable {
        public var name: String
        public var rpm: Int
        public init(name: String, rpm: Int) {
            self.name = name
            self.rpm = rpm
        }
    }
    /// A program that uses the GPU now.
    public struct Render: Codable, Hashable, Sendable {
        public var name: String
        /// Missing for a render that was started outside Bullpen.
        public var job: JobID?
        public var file: String?
        public init(name: String, job: JobID? = nil, file: String? = nil) {
            self.name = name
            self.job = job
            self.file = file
        }
    }

    public var model: String?
    public var chip: String?
    public var system: String
    public var gpuPercent: Double?
    public var cpuPercent: Double?
    public var memoryUsedBytes: Int64?
    public var memoryTotalBytes: Int64
    /// What programs can still take before macOS has to compress memory.
    public var memoryAvailableBytes: Int64
    /// Of the startup disk.
    public var diskFreeBytes: Int64?
    public var diskTotalBytes: Int64?
    public var gpuTemperature: Double?
    public var cpuTemperature: Double?
    public var fans: [Fan]?
    public var gpuWatts: Double?
    /// On some chips this is an estimate, and macOS doesn't say on which.
    public var cpuWatts: Double?
    public var systemWatts: Double?
    public var batteryPercent: Int?
    public var isOnBattery: Bool?
    /// The last time the GPU was reset while Bullpen looked.
    public var gpuResetAt: Date?
    /// Whether resets go unnoticed, because this account can't read the reports macOS writes about them.
    public var areGPUResetsHidden: Bool?
    public var rendering: [Render]
    /// Why nothing can start right now, if that is so.
    public var hold: String?

    public init(system: String, memoryTotalBytes: Int64, memoryAvailableBytes: Int64) {
        self.system = system
        self.memoryTotalBytes = memoryTotalBytes
        self.memoryAvailableBytes = memoryAvailableBytes
        rendering = []
    }
}
