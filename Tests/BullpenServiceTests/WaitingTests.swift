import Foundation
import Synchronization
import Testing

@testable import BullpenService

@Suite("Waiting for something that may never come", .timeLimit(.minutes(1)))
struct WaitingTests {
    private let folder = URL(filePath: "/pretend-\(UUID().uuidString)")

    @Test("A pause that was cut short before it began doesn't begin")
    func rest() async {
        var rest = Rest()
        rest.cutShort()
        await rest.begin(.seconds(600)).value
    }

    @Test("Work comes back with its result or its error")
    func answers() async throws {
        struct Broken: Error {}
        let work = DriveWork()
        let wait = DriveWork.Wait()
        let seven = await work.run(in: folder, patience: .seconds(600), wait: wait) { 7 }
        #expect(try seven?.get() == 7)
        let broken = await work.run(in: folder, patience: .seconds(600), wait: wait) { throw Broken() }
        #expect(throws: Broken.self) { try broken?.get() }
    }

    @Test("Waiting that was cut short before it began ends at once")
    func cutShortBefore() async {
        let wait = DriveWork.Wait()
        wait.cutShort()
        let answer = await DriveWork().run(in: folder, patience: .seconds(600), wait: wait) {
            Thread.sleep(forTimeInterval: 1)
        }
        #expect(answer == nil)
    }

    @Test(
        "Work that nobody waits for any more doesn't begin, and later work comes after what is still going on"
    )
    func givenUp() async throws {
        let work = DriveWork()
        let isBack = DispatchSemaphore(value: 0)
        let done = Shared([String]())
        let first = await work.run(in: folder, patience: .milliseconds(50), wait: .init()) {
            isBack.wait()
            done.withLock { $0.append("first") }
        }
        let second = await work.run(in: folder, patience: .milliseconds(50), wait: .init()) {
            done.withLock { $0.append("second") }
        }
        #expect(first == nil && second == nil)
        // Another folder isn't held up.
        let other = await work.run(in: URL(filePath: "/other"), patience: .seconds(600), wait: .init()) {
            true
        }
        #expect(try other?.get() == true)
        isBack.signal()
        let third = await work.run(in: folder, patience: .seconds(600), wait: .init()) {
            done.withLock { $0.append("third") }
        }
        #expect(third != nil)
        #expect(done.withLock { $0 } == ["first", "third"])
    }
}
