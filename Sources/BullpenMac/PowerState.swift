import Foundation
import IOKit.ps

/// The battery of a laptop. A Mac without one has no power state.
public struct PowerState: Hashable, Sendable {
    public var isOnBattery: Bool
    public var percent: Int?

    public init(isOnBattery: Bool, percent: Int?) {
        self.isOnBattery = isOnBattery
        self.percent = percent
    }

    /// Reads the descriptions macOS gives of its power sources. A backup supply on a desktop Mac isn't a battery.
    init?(sources: [[String: Any]]) {
        guard
            let battery = sources.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }),
            let state = battery[kIOPSPowerSourceStateKey] as? String
        else { return nil }
        var percent: Int?
        if let charge = battery[kIOPSCurrentCapacityKey] as? Int,
            let full = battery[kIOPSMaxCapacityKey] as? Int, full > 0
        {
            percent = Int((Double(charge) / Double(full) * 100).rounded())
        }
        self.init(isOnBattery: state == kIOPSBatteryPowerValue, percent: percent)
    }

    /// Nil on a Mac without a battery, or if macOS doesn't say.
    public static func now() -> PowerState? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        return PowerState(
            sources: list.compactMap {
                IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any]
            })
    }
}
