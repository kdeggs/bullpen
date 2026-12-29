import Foundation
import Testing

@testable import BullpenCore

@Suite("When the queue is done")
struct FinishPlanTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func job(
        _ id: Int, _ rest: ClosedRange<Double>?, _ workload: Workload = .gpu, after: [Int] = [],
        keepsHours: Bool = false
    ) -> FinishPlan.Job {
        .init(
            id: JobID(id), rest: rest, workload: workload, waitsFor: Set(after.map { JobID($0) }),
            keepsHours: keepsHours)
    }
    private func plan(_ jobs: [FinishPlan.Job], places: Int = 1) -> FinishPlan {
        FinishPlan(jobs, places: places, from: start) { $0.addingTimeInterval($1 + 1000) }
    }
    private func unknown(_ plan: FinishPlan) -> [Int] { plan.unknown.map(\.number).sorted() }
    private func seconds(_ plan: FinishPlan, _ id: Int) -> ClosedRange<Double>? {
        plan.finish[JobID(id)].map {
            $0.lowerBound.timeIntervalSince(start)...$0.upperBound.timeIntervalSince(start)
        }
    }

    @Test("GPU jobs come one after the other, and CPU jobs run beside them")
    func order() {
        let plan = plan([job(1, 10...20), job(2, 30...40), job(3, 5...6, .cpu)])
        #expect(seconds(plan, 1) == 10...20)
        #expect(seconds(plan, 2) == 40...60)
        #expect(seconds(plan, 3) == 5...6)
        #expect(plan.unknown.isEmpty)
    }

    @Test("With two places, the next job takes the one that is free first")
    func twoPlaces() {
        let plan = plan([job(1, 100...100), job(2, 10...10), job(3, 20...20), job(4, 5...5)], places: 2)
        #expect(seconds(plan, 3) == 30...30)
        #expect(seconds(plan, 4) == 35...35)
    }

    @Test("A job after another one starts when that one is done, or at once if it is over already")
    func dependencies() {
        let plan = plan([
            job(1, 50...60), job(2, 10...10, .cpu, after: [1]), job(3, 10...10, .cpu, after: [9]),
        ])
        #expect(seconds(plan, 2) == 60...70)
        #expect(seconds(plan, 3) == 10...10)
    }

    @Test("Behind a job that nobody can estimate, nobody knows either, except in another place")
    func behindUnknown() {
        let one = plan([job(1, nil), job(2, 10...10), job(3, 5...5, .cpu), job(4, 5...5, .cpu, after: [1])])
        #expect(unknown(one) == [1, 2, 4] && seconds(one, 3) == 5...5)
        let two = plan([job(1, nil), job(2, 10...10), job(3, 10...10)], places: 2)
        #expect(unknown(two) == [1] && seconds(two, 3) == 20...20)
        // It hasn't got a place yet, so it keeps nobody else from one.
        let waiting = plan([job(1, nil, .cpu), job(2, 9...9, after: [1]), job(3, 10...10)])
        #expect(unknown(waiting) == [1, 2] && seconds(waiting, 3) == 10...10)
    }

    @Test("Long renders keep to their hours")
    func hours() {
        #expect(seconds(plan([job(1, 10...20, keepsHours: true), job(2, 1...1)]), 2) == 1011...1021)
    }
}
