import Testing

@testable import BullpenCore

@Suite("Which frame comes next")
struct FrameOrderTests {
    private func set(_ text: String) -> FrameSet { text.isEmpty ? FrameSet() : try! FrameSet(parsing: text) }

    /// Renders until the job stops, and says in which order.
    private func run(_ order: FrameOrder, isApproved: Bool = true, done: FrameSet = FrameSet()) -> (
        [Int], FrameOrder.Next
    ) {
        var done = done
        var rendered: [Int] = []
        while true {
            let next = order.next(done: done, isApproved: isApproved)
            guard case .render(let frame) = next else { return (rendered, next) }
            #expect(!done.contains(frame), "frame \(frame) twice")
            rendered.append(frame)
            done = done.union(FrameSet(frame...frame))
        }
    }

    @Test("Frames come in order, and none twice")
    func plain() {
        let (frames, end) = run(FrameOrder(frames: set("1-5")))
        #expect(frames == [1, 2, 3, 4, 5])
        #expect(end == .ended(setAside: FrameSet()))
    }

    @Test("Test frames come first, and the rest waits for approval")
    func testFrames() {
        let order = FrameOrder(frames: set("1-5"), testFrames: set("3,5"), firstFrames: set("4"))
        #expect(order.early == set("3-5"))
        #expect(FrameOrder(frames: set("3-30"), everyNth: 10).early == set("3,13,23"))
        #expect(FrameOrder(frames: set("1-400x20"), everyNth: 10).early == set("1,201"))
        let (tests, waiting) = run(order, isApproved: false)
        #expect(tests == [3, 5])
        #expect(waiting == .needsApproval)
        #expect(run(order, done: set("3,5")).0 == [4, 1, 2])
    }

    @Test("A test frame that was set aside doesn't hold up the approval forever")
    func failedTestFrame() {
        let order = FrameOrder(frames: set("1-3"), testFrames: set("2"))
        #expect(order.next(done: FrameSet(), setAside: set("2"), isApproved: false) == .needsApproval)
    }

    @Test("Every nth frame first, then the ones in between")
    func everyNth() {
        #expect(run(FrameOrder(frames: set("1-7"), everyNth: 3)).0 == [1, 4, 7, 2, 3, 5, 6])
        #expect(
            run(FrameOrder(frames: set("1-7"), firstFrames: set("5"), everyNth: 3)).0 == [
                5, 1, 4, 7, 2, 3, 6,
            ])
    }

    @Test("Resuming renders only what is missing")
    func resume() {
        #expect(run(FrameOrder(frames: set("1-6")), done: set("1-2,5")).0 == [3, 4, 6])
    }

    @Test("Frames that were set aside are named at the end, and don't stop the others")
    func setAside() {
        let order = FrameOrder(frames: set("1-3"))
        #expect(order.next(done: set("1"), setAside: set("2"), isApproved: true) == .render(3))
        #expect(
            order.next(done: set("1,3"), setAside: set("2,9"), isApproved: true) == .ended(setAside: set("2"))
        )
    }

    @Test("Nothing to render is an end, not a wait")
    func empty() {
        #expect(
            FrameOrder(frames: FrameSet()).next(done: FrameSet(), isApproved: true)
                == .ended(setAside: FrameSet()))
    }
}
