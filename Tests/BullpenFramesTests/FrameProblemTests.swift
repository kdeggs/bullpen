import Testing

@testable import BullpenFrames

@Suite("Frame problems")
struct FrameProblemTests {
    @Test("Sizes tell problems apart")
    func sizes() {
        #expect(FrameProblem.wrongSize(width: 1, height: 2) != .wrongSize(width: 2, height: 1))
    }
}
