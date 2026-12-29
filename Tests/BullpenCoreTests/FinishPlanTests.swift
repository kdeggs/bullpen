import Foundation
import Testing

@testable import BullpenCore

@Suite("When the queue is done")
struct FinishPlanTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func job(
        _ id: Int, _ rest: ClosedRange<Double>?, _ workload: Workload = .gpu, after: [Int] = [],
        isRendering: Bool = false
    ) -> FinishPlan.Job {
        .init(
            id: JobID(id), rest: rest, workload: workload, isRendering: isRendering,
            waitsFor: Set(after.map { JobID($0) }))
    }

    /// When each job is done, in seconds from now. A job that nobody can say it for is missing.
    private func ends(
        _ jobs: [FinishPlan.Job], stuck: [Int] = [], places: Int = 1, hours: FinishPlan.Hours? = nil
    ) -> [Int: ClosedRange<Double>] {
        let plan = FinishPlan(
            jobs, stuck: Set(stuck.map { JobID($0) }), places: places, from: start, hours: hours)
        return Dictionary(
            uniqueKeysWithValues: plan.finish.map { id, finish in
                (
                    id.number,
                    finish.lowerBound.timeIntervalSince(start)...finish.upperBound.timeIntervalSince(start)
                )
            })
    }

    @Test("GPU jobs come one after the other, and CPU jobs run beside them")
    func order() {
        #expect(
            ends([job(1, 10...20), job(2, 30...40), job(3, 5...6, .cpu)])
                == [1: 10...20, 2: 40...60, 3: 5...6])
    }

    @Test("What is rendering keeps its place, also if the limit is lower now")
    func rendering() {
        let jobs = [job(3, 1...1), job(1, 50...50, isRendering: true), job(2, 9...9, isRendering: true)]
        #expect(ends(jobs) == [1: 50...50, 2: 9...9, 3: 10...10])
    }

    @Test("With two places, the next job takes the one that is free first")
    func twoPlaces() {
        let jobs = [job(1, 100...100), job(2, 10...10), job(3, 20...20), job(4, 5...5)]
        #expect(ends(jobs, places: 2) == [1: 100...100, 2: 10...10, 3: 30...30, 4: 35...35])
    }

    @Test("A job after another one starts when that one is done, wherever it is in line, and others pass it")
    func dependencies() {
        let jobs = [
            job(1, 10...10, after: [2]), job(2, 50...60, .cpu), job(3, 10...10, .cpu, after: [9]),
            job(4, 20...20),
        ]
        #expect(ends(jobs) == [1: 60...70, 2: 50...60, 3: 10...10, 4: 20...20])
    }

    @Test("Behind a job that nobody can estimate, nobody knows either, except in another place")
    func behindUnknown() {
        let jobs = [job(1, nil), job(2, 10...10), job(3, 5...5, .cpu), job(4, 5...5, .cpu, after: [1])]
        #expect(ends(jobs) == [3: 5...5])
        #expect(
            ends([job(1, nil), job(2, 10...10), job(3, 10...10)], places: 2) == [2: 10...10, 3: 20...20])
        // Nobody knows when these can start, so they keep nobody else from a place.
        #expect(ends([job(1, 9...9, after: [7]), job(2, 10...10)], stuck: [7]) == [2: 10...10])
        #expect(ends([job(1, 9...9, after: [2]), job(2, 9...9, after: [1])]).isEmpty)
    }

    @Test("Long renders wait for their hours while short ones go ahead, and the last part of one runs on")
    func hours() {
        // Open from 1000 to 2000 seconds, and again from 11,000.
        let start = start
        let hours = FinishPlan.Hours(longRender: 100) { date in
            let now = date.timeIntervalSince(start)
            return start.addingTimeInterval(now < 1000 ? 1000 : now < 2000 ? now : max(now, 11_000))
        } end: { date, seconds in
            let begin = max(1000, date.timeIntervalSince(start))
            return start.addingTimeInterval(
                begin + seconds <= 2000 ? begin + seconds : 11_000 + seconds - (2000 - begin))
        }
        #expect(
            ends([job(1, 500...500), job(2, 30...30), job(3, 40...40)], hours: hours)
                == [1: 1500...1500, 2: 30...30, 3: 70...70])
        // 1,050 seconds: 950 within the hours, and the last 100 go on past their end or fit in before.
        #expect(ends([job(1, 1050...1050)], hours: hours) == [1: 2050...2050])
    }
}
