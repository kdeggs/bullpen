/// Decides which frame of a job comes next.
///
/// Test frames come first, and the rest waits until someone has approved them. Then the frames someone wants to see
/// early, and then everything else in order.
public struct FrameOrder: Hashable, Sendable {
    public enum Next: Hashable, Sendable {
        case render(Int)
        /// Every test frame is there, and nobody has approved them yet.
        case needsApproval
        /// Nothing is left to do. Frames that were set aside are named, lowest first.
        case ended(setAside: FrameSet)
    }

    public var frames: FrameSet
    public var testFrames: FrameSet
    public var firstFrames: FrameSet
    /// Renders every nth frame before the ones in between, for an early look at the whole shot.
    public var everyNth: Int

    public init(
        frames: FrameSet, testFrames: FrameSet = FrameSet(), firstFrames: FrameSet = FrameSet(),
        everyNth: Int = 1
    ) {
        self.frames = frames
        self.testFrames = testFrames
        self.firstFrames = firstFrames
        self.everyNth = max(1, everyNth)
    }

    /// - Parameters:
    ///   - done: Frames that were read back and are in place.
    ///   - setAside: Frames that failed on every retry.
    public func next(done: FrameSet, setAside: FrameSet = FrameSet(), isApproved: Bool) -> Next {
        let settled = done.union(setAside)
        // A test frame outside the range still renders, because someone asked to see it.
        if let frame = testFrames.subtracting(settled).first { return .render(frame) }
        if !testFrames.isEmpty, !isApproved { return .needsApproval }
        let left = frames.union(firstFrames).subtracting(settled)
        if let frame = left.intersection(firstFrames).first { return .render(frame) }
        guard let lowest = left.first else {
            return .ended(setAside: setAside.intersection(frames.union(firstFrames).union(testFrames)))
        }
        if let frame = left.intersection(everyNthFrame).first { return .render(frame) }
        return .render(lowest)
    }

    /// The ones that show the whole shot early. Empty if the frames come in sequence.
    private var everyNthFrame: FrameSet {
        guard everyNth > 1 else { return FrameSet() }
        return FrameSet(frames.frames.enumerated().filter { $0.offset % everyNth == 0 }.map(\.element))
    }

    /// Everything that somebody wants to see before the rest. Empty if they didn't say.
    public var early: FrameSet { testFrames.union(firstFrames).union(everyNthFrame) }
}
