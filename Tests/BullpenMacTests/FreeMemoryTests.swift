import Foundation
import Testing

@testable import BullpenMac

@Suite("Free memory")
struct FreeMemoryTests {
    @Test("Counts unused pages, file cache and disposable memory, and speculative pages only once")
    func formula() {
        let memory = FreeMemory(
            total: 1_000_000, pageSize: 100,
            pages: .init(free: 50, speculative: 10, fileBacked: 300, purgeable: 7))
        #expect(memory == FreeMemory(total: 1_000_000, free: 34_700))
    }

    @Test("Stays between nothing and everything when the counts were taken at different moments")
    func limits() {
        let none = FreeMemory(
            total: 1000, pageSize: 100, pages: .init(free: 1, speculative: 2, fileBacked: 0, purgeable: 0))
        #expect(none.free == 0)
        let all = FreeMemory(
            total: 1000, pageSize: 100, pages: .init(free: 9, speculative: 0, fileBacked: 9, purgeable: 0))
        #expect(all.free == 1000)
    }

    @Test("Reads this Mac")
    func now() throws {
        let memory = try #require(FreeMemory.now())
        #expect(memory.total == Int64(ProcessInfo.processInfo.physicalMemory))
        #expect(memory.free > 0 && memory.free < memory.total)
    }
}
