import Foundation

/// One line of `macmon pipe`, as version 0.13 writes it.
///
/// macmon writes 0 for some things it couldn't read. A running Mac never uses 0 watts or runs at 0 MHz, so those
/// become nil here.
public struct Macmon: Hashable, Sendable {
    public struct Fan: Hashable, Sendable {
        public var name: String
        /// 0 when the fan is standing still.
        public var rpm: Int
        public var maximumRPM: Int?

        public init(name: String, rpm: Int, maximumRPM: Int? = nil) {
            self.name = name
            self.rpm = rpm
            self.maximumRPM = maximumRPM
        }
    }

    public var time: Date?
    /// Degrees Celsius, averaged over the sensors.
    public var cpuTemperature: Double?
    public var gpuTemperature: Double?
    /// Nil if there are none. macmon doesn't say whether the Mac has no fans or they couldn't be read.
    public var fans: [Fan]?
    /// Percent of the time that the cores were working, whatever their speed.
    public var cpuPercent: Double?
    public var gpuPercent: Double?
    /// Watts. On some chips the CPU's part is an estimate, and macmon doesn't mark it.
    public var cpuPower: Double?
    public var gpuPower: Double?
    public var chipPower: Double?
    /// Watts for the whole Mac.
    public var systemPower: Double?
    /// Bytes.
    public var memoryUsed: Int64?
    public var memoryTotal: Int64?
    public var swapUsed: Int64?
    /// Bytes per second.
    public var diskRead: Int64?
    public var diskWrite: Int64?

    /// Nil if the line isn't a JSON object. A field that is missing or has an unexpected type is nil by itself.
    public init?(line: String) {
        guard let values = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            return nil
        }
        func aboveZero(_ key: String) -> Double? {
            (values[key] as? Double).flatMap { $0 > 0 ? $0 : nil }
        }

        time = (values["timestamp"] as? String).flatMap {
            try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        let temperatures = values["temp"] as? [String: Any]
        cpuTemperature = temperatures?["cpu_temp_avg"] as? Double
        gpuTemperature = temperatures?["gpu_temp_avg"] as? Double

        let fans = (values["fans"] as? [[String: Any]])?.compactMap { fan -> Fan? in
            guard let name = fan["name"] as? String, let rpm = fan["rpm"] as? Int else { return nil }
            return Fan(name: name, rpm: rpm, maximumRPM: fan["max_rpm"] as? Int)
        }
        self.fans = fans?.isEmpty == false ? fans : nil

        cpuPercent = aboveZero("cpu_active_ratio").map { $0 * 100 }
        // Without a frequency, macmon had no source for the GPU's use either.
        gpuPercent =
            aboveZero("gpu_freq_mhz") == nil
            ? nil : (values["gpu_active_ratio"] as? Double).map { $0 * 100 }

        cpuPower = aboveZero("cpu_power")
        gpuPower = aboveZero("gpu_power")
        chipPower = aboveZero("chip_power")
        // Without a reading for the whole Mac, macmon repeats the chip's power.
        systemPower = aboveZero("sys_power").flatMap { $0 > chipPower ?? 0 ? $0 : nil }

        let memory = values["memory"] as? [String: Any]
        memoryUsed = memory?["ram_usage"] as? Int64
        memoryTotal = memory?["ram_total"] as? Int64
        swapUsed = memory?["swap_usage"] as? Int64
        diskRead = values["disk_read"] as? Int64
        diskWrite = values["disk_write"] as? Int64
    }
}
