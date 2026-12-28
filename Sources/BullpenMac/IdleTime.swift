import Foundation
import IOKit

/// How long nobody has touched the Mac.
public enum IdleTime {
    /// Seconds since the last keyboard, mouse or trackpad input. Nil if macOS doesn't say.
    ///
    /// The input system publishes this number itself. Nothing listens to input, so macOS has nothing to ask about.
    public static func now() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(
            service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)
        guard let nanoseconds = value?.takeRetainedValue() as? Int64 else { return nil }
        return Double(nanoseconds) / 1_000_000_000
    }
}
