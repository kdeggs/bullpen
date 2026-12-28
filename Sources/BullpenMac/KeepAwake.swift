import Foundation
import IOKit.pwr_mgt
import Synchronization

/// Keeps the Mac from going to sleep by itself while a job runs. The display may still sleep, and closing a laptop still
/// does what it always does.
public final class KeepAwake: Sendable {
    private let assertion = Mutex<IOPMAssertionID?>(nil)

    public init() {}
    deinit { set(false) }

    public func set(_ isNeeded: Bool) {
        assertion.withLock { current in
            if isNeeded, current == nil {
                var id = IOPMAssertionID(0)
                let result = IOPMAssertionCreateWithName(
                    kIOPMAssertPreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "Bullpen is rendering" as CFString, &id)
                if result == kIOReturnSuccess { current = id }
            } else if !isNeeded, let id = current {
                IOPMAssertionRelease(id)
                current = nil
            }
        }
    }
}
