import Foundation
import Testing

@testable import BullpenMac

@Suite("macmon readings")
struct MacmonTests {
    private let full = """
        {"timestamp":"2030-01-02T03:04:05.500000+00:00","temp":{"cpu_temp_avg":61.5,"gpu_temp_avg":70},\
        "memory":{"ram_total":34359738368,"ram_usage":21474836480,"swap_total":4294967296,"swap_usage":1024},\
        "fans":[{"name":"fan0","rpm":0,"max_rpm":5000},{"name":"fan1","rpm":2100,"max_rpm":null}],\
        "cpu_scaled_ratio":0.125,"cpu_active_ratio":0.25,"cpu_tiers":[],\
        "gpu_freq_mhz":1300,"gpu_scaled_ratio":0.5,"gpu_active_ratio":0.75,\
        "cpu_power":4.5,"gpu_power":20.25,"ane_power":0.0,"chip_power":26.0,"sys_power":41.5,\
        "disk_read":0,"disk_write":2048,"a_later_field":{"x":1}}
        """

    @Test("Reads every field")
    func everything() throws {
        let reading = try #require(Macmon(line: full))
        #expect(reading.time == Date(timeIntervalSince1970: 1_893_553_445.5))
        #expect(reading.cpuTemperature == 61.5)
        #expect(reading.gpuTemperature == 70)
        // A fan that stands still is a real reading.
        #expect(
            reading.fans == [
                Macmon.Fan(name: "fan0", rpm: 0, maximumRPM: 5000), Macmon.Fan(name: "fan1", rpm: 2100),
            ])
        #expect(reading.cpuPercent == 25)
        #expect(reading.gpuPercent == 75)
        #expect(reading.cpuPower == 4.5)
        #expect(reading.gpuPower == 20.25)
        #expect(reading.chipPower == 26)
        #expect(reading.systemPower == 41.5)
        #expect(reading.memoryUsed == 21_474_836_480)
        #expect(reading.memoryTotal == 34_359_738_368)
        #expect(reading.swapUsed == 1024)
        #expect(reading.diskRead == 0)
        #expect(reading.diskWrite == 2048)
    }

    private let empty = Macmon(line: "{}")

    @Test("What macmon couldn't read is unknown, not zero")
    func unavailable() {
        let line = """
            {"temp":{"cpu_temp_avg":null,"gpu_temp_avg":null},"fans":[],"cpu_active_ratio":0.0,\
            "gpu_freq_mhz":0,"gpu_active_ratio":0.0,"cpu_power":0.0,"gpu_power":0.0,"chip_power":0.0,\
            "sys_power":0.0,"disk_read":null,"disk_write":null}
            """
        #expect(Macmon(line: line) == empty)
        #expect(empty?.fans == nil)
    }

    @Test("An idle GPU is 0%")
    func idleGPU() {
        #expect(Macmon(line: #"{"gpu_freq_mhz":338,"gpu_active_ratio":0.0}"#)?.gpuPercent == 0)
    }

    @Test("The chip's power isn't shown as the power of the whole Mac")
    func repeatedPower() {
        let reading = Macmon(line: #"{"chip_power":12.5,"sys_power":12.5}"#)
        #expect(reading?.chipPower == 12.5)
        #expect(reading?.systemPower == nil)
    }

    @Test("One field of the wrong type doesn't spoil the others")
    func wrongType() {
        let reading = Macmon(
            line: #"{"temp":"hot","fans":[{"name":"fan0"}],"cpu_power":"x","gpu_power":3.5}"#)
        #expect(reading?.gpuPower == 3.5)
        #expect(reading?.cpuTemperature == nil)
        #expect(reading?.fans == nil)
        #expect(reading?.cpuPower == nil)
    }

    @Test(
        "A line that isn't an object is refused", arguments: ["", "[1]", "Error: no sensors", "{\"temp\":"])
    func notAnObject(line: String) {
        #expect(Macmon(line: line) == nil)
    }
}
