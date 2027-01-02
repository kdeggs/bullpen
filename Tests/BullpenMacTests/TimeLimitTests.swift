import Foundation
import Synchronization
import Testing

@testable import BullpenMac

@Suite("Time limits")
struct TimeLimitTests {
    @Test(
        "A limit ends a wait on time, also while every thread that is shared is at work",
        .timeLimit(.minutes(1)))
    func busy() async throws {
        let mayEnd = DispatchSemaphore(value: 0)
        let count = 1000
        for _ in 0..<count { DispatchQueue.global().async { mayEnd.wait() } }
        // Whatever happens, the others get their threads back.
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 6)
            for _ in 0..<count { mayEnd.signal() }
        }
        let (began, drive) = (ContinuousClock.now, DispatchSemaphore(value: 0))
        defer { drive.signal() }
        let answer = await DriveWork().run(in: "a drive", patience: .seconds(1), wait: .init()) { _ in
            drive.wait()
        }
        #expect(answer == nil && ContinuousClock.now - began < .seconds(4))
    }
}
