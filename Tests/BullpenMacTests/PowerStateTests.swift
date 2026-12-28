import Testing

@testable import BullpenMac

@Suite("Power and idle time")
struct PowerStateTests {
    private func source(_ type: String, _ state: String?, _ charge: Int?, of full: Int?) -> [String: Any] {
        var source: [String: Any] = ["Type": type]
        source["Power Source State"] = state
        source["Current Capacity"] = charge
        source["Max Capacity"] = full
        return source
    }

    @Test("Reads a laptop's battery, also when another source is listed first")
    func battery() {
        let supply = source("UPS", "AC Power", 100, of: 100)
        let battery = source("InternalBattery", "Battery Power", 30, of: 60)
        #expect(PowerState(sources: [supply, battery]) == PowerState(isOnBattery: true, percent: 50))
        let charging = source("InternalBattery", "AC Power", 80, of: 100)
        #expect(PowerState(sources: [charging]) == PowerState(isOnBattery: false, percent: 80))
    }

    @Test("A Mac without a battery has nothing to show, even with a backup supply")
    func noBattery() {
        #expect(PowerState(sources: []) == nil)
        #expect(PowerState(sources: [source("UPS", "Battery Power", 50, of: 100)]) == nil)
    }

    @Test("Missing values stay unknown")
    func missing() {
        #expect(PowerState(sources: [source("InternalBattery", nil, 50, of: 100)]) == nil)
        let battery = PowerState(sources: [source("InternalBattery", "AC Power", nil, of: 100)])
        #expect(battery == PowerState(isOnBattery: false, percent: nil))
        #expect(PowerState(sources: [source("InternalBattery", "AC Power", 0, of: 0)])?.percent == nil)
    }

    @Test("What this Mac says is possible")
    func now() {
        if let percent = PowerState.now()?.percent { #expect((0...100).contains(percent)) }
        if let idle = IdleTime.now() { #expect(idle >= 0) }
    }
}
