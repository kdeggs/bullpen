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
        arguments: [1, 5, 10])
    func recorded(_ step: Int) throws {
        var (inside, all) = (0, 0)
        for render in RecordedRenders.all {
            let result = try replay(render.seconds, every: step)
            print(
                "every \(step): \(result.inside) of \(result.all), width \(Int(result.width * 100))%  \(render.name)"
            )
            (inside, all) = (inside + result.inside, all + result.all)
        }
        #expect(Double(inside) >= 0.8 * Double(all), "\(inside) of \(all)")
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

    @Test("Loading the program counts, and so does what the current frame has done")
    func loadingAndCurrent() throws {
        let left = FrameSet([21, 22, 23])
        let plain = try #require(TimeEstimate(done: alike, left: left))
        let loading = try #require(TimeEstimate(done: alike, left: left, loading: 100))
        #expect(
            abs(loading.most - plain.most - 100) < 0.001 && abs(loading.least - plain.least - 100) < 0.001)
        let halfway = try #require(TimeEstimate(done: alike, left: left, current: .init(elapsed: 30)))
        #expect(abs(plain.most - halfway.most - 30) < 0.001)
        let over = try #require(TimeEstimate(done: alike, left: left, current: .init(elapsed: 500)))
        #expect(abs(plain.most - over.most - 60) < 0.001, "it can't take off more than a frame")
    }

    @Test("A frame that turns out slow makes the estimate longer while it renders, and an early sign doesn't")
    func slowFrame() throws {
        let left = FrameSet([21, 22, 23])
        func most(_ elapsed: Double, _ progress: Double) throws -> Double {
            try #require(
                TimeEstimate(done: alike, left: left, current: .init(elapsed: elapsed, progress: progress))
            ).most
        }
        let usual = try most(30, 0.5)
        #expect(abs(try most(90, 0.5) - (usual + 120 - 60)) < 0.001, "180 s for this one, and 90 s are over")
        #expect(try most(30, 0.05) == usual, "the first samples say little")
        #expect(try most(30, 0.45) == usual, "a little slower is within the range")
    }

    @Test("One frame that got stuck doesn't make all others slow")
    func stuckFrame() throws {
        let left = FrameSet(21...120)
        let stuck = try #require(
            TimeEstimate(done: alike.dropLast() + [Frame(20, seconds: 3600)], left: left))
        #expect(stuck.least < 100 * 60 && stuck.most < 2.5 * 100 * 60)
    }
}
