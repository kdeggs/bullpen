import Foundation
import Testing

@testable import BullpenCore

@Suite("Time left")
struct TimeEstimateTests {
    private typealias Frame = TimeEstimate.Frame

    /// Goes through a render frame by frame, from its first tenth onward. Returns how often the real rest was inside the
    /// range, and how wide the range usually was, compared with its middle.
    private func replay(_ seconds: [Double], every step: Int = 1) throws -> (
        inside: Int, all: Int, width: Double
    ) {
        let first = Array(stride(from: 0, to: seconds.count, by: step))
        let order = first + seconds.indices.filter { !$0.isMultiple(of: step) }
        var (inside, widths) = (0, [Double]())
        for count in max(3, (seconds.count + 9) / 10)..<seconds.count {
            let left = order[count...]
            let estimate = try #require(
                TimeEstimate(
                    done: order[..<count].map { Frame($0, seconds: seconds[$0]) }, left: FrameSet(Array(left))
                ))
            let real = left.reduce(0) { $0 + seconds[$1] }
            if estimate.least...estimate.most ~= real { inside += 1 }
            widths.append((estimate.most - estimate.least) / (estimate.most + estimate.least) * 2)
        }
        return (inside, widths.count, widths.sorted()[widths.count / 2])
    }

    @Test(
        "On recorded renders, the real time is inside the range at least 8 times out of 10",
        arguments: [1, 5, 10], [false, true])
    func recorded(_ step: Int, _ isBackwards: Bool) throws {
        var (inside, all) = (0, 0)
        for render in RecordedRenders.all {
            // The same frames the other way round are another shot, which nobody has looked at to choose the numbers.
            let seconds = isBackwards ? render.seconds.reversed() : render.seconds
            let result = try replay(seconds, every: step)
            (inside, all) = (inside + result.inside, all + result.all)
        }
        #expect(Double(inside) >= 0.8 * Double(all), "\(inside) of \(all)")
    }

    @Test(
        "A shot that gets heavier all the time gets a range that opens upward, and one that gets lighter downward"
    )
    func trend() throws {
        func doubts(_ change: Double) throws -> (below: Double, above: Double) {
            let done = (1...30).map { Frame($0, seconds: 60 * pow(change, Double($0))) }
            let estimate = try #require(TimeEstimate(done: done, left: FrameSet(31...60)))
            let level = done[29].seconds * 30
            return (level / estimate.least, estimate.most / level)
        }
        let (heavier, lighter) = (try doubts(1.03), try doubts(1 / 1.03))
        #expect(heavier.above > 1.5 && lighter.below > 1.5)
        #expect(heavier.above > heavier.below * 1.2 && lighter.below > lighter.above * 1.2)
        // Three times as heavy at the end as at the start.
        let shot = (0..<150).map { 60 * pow(3, Double($0) / 150) }
        let result = try replay(shot)
        #expect(result.inside * 2 > result.all, "\(result.inside) of \(result.all)")
    }

    @Test("The range is narrow where frames are alike, and where frames all over the shot are finished")
    func width() throws {
        let steady = try #require(RecordedRenders.all.last).seconds
        #expect(try replay(steady).width < 0.2)
        let shot = RecordedRenders.all[0].seconds
        #expect(try replay(shot, every: 5).width < 0.25)
        #expect(try replay(shot).width > 0.5, "nobody can know what comes next in this one")
    }

    @Test("It takes three frames, and nothing left takes no time")
    func limits() {
        let two = [Frame(1, seconds: 5), Frame(2, seconds: 5)]
        #expect(TimeEstimate(done: two, left: FrameSet([3])) == nil)
        #expect(TimeEstimate(done: two + [Frame(3, seconds: 0)], left: FrameSet([4])) == nil)
        let done = two + [Frame(3, seconds: 5)]
        #expect(TimeEstimate(done: done, left: FrameSet())?.most == 0)
    }

    private let alike = (1...20).map { Frame($0, seconds: 60) }

    @Test("Loading the program counts")
    func loading() throws {
        let left = FrameSet([21, 22, 23])
        let plain = try #require(TimeEstimate(done: alike, left: left))
        let loading = try #require(TimeEstimate(done: alike, left: left, loading: 100))
        #expect(
            abs(loading.most - plain.most - 100) < 0.001 && abs(loading.least - plain.least - 100) < 0.001)
    }

    private func last(_ elapsed: Double, _ progress: Double? = nil, of done: [Frame]? = nil, number: Int = 21)
        throws -> ClosedRange<Double>
    {
        let estimate = try #require(
            TimeEstimate(
                done: done ?? alike, left: FrameSet([number]),
                current: .init(number, elapsed: elapsed, progress: progress)))
        return estimate.least...estimate.most
    }

    @Test("The frame that is rendering speaks for itself once a part of it is done")
    func currentFrame() throws {
        // Half of it took 90 seconds, although the others took 60 for all of it.
        let half = try last(90, 0.5)
        #expect(abs(half.lowerBound - 76.5) < 0.001 && abs(half.upperBound - 103.5) < 0.001)
        #expect(try last(30, 0.05) == last(30), "the first samples say little")
        #expect(try last(30).contains(30))
        // A heavy frame between heavy ones isn't a surprise.
        let done =
            (1...20).map { Frame($0, seconds: 10) } + [Frame(30, seconds: 100), Frame(32, seconds: 100)]
        #expect(try last(50, of: done, number: 31).contains(50))
    }

    @Test("A frame that takes much longer than the others may go on for a while")
    func hangingFrame() throws {
        #expect(try last(36_000) == 0...18_000)
        #expect(try last(-3600) == last(0), "somebody set the clock back")
    }

    @Test("One frame that got stuck doesn't make all others slow")
    func stuckFrame() throws {
        let left = FrameSet(21...120)
        let stuck = try #require(
            TimeEstimate(done: alike.dropLast() + [Frame(20, seconds: 3600)], left: left))
        #expect(stuck.least < 100 * 60 && stuck.most < 2.5 * 100 * 60)
    }
}
