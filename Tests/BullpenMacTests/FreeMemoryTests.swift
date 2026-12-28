import Testing

@testable import BullpenMac

@Suite("Memory")
struct FreeMemoryTests {
    @Test("Keeps what it is given")
    func values() {
        #expect(FreeMemory(total: 2, free: 1).free == 1)
    }
}
