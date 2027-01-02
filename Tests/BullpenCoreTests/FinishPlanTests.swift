import Foundation
import Testing

@testable import BullpenCore

@Suite("When the queue is done")
struct FinishPlanTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private static let gb: Int64 = 1 << 30

    /// A job with its forecast, in the order of the line.
    private struct Entry {
        var facts: JobFacts
        var work: FinishPlan.Work
    }

    private func job(
        _ id: Int, _ rest: ClosedRange<Double>?, _ workload: Workload = .gpu, frame: Double? = nil,
        after: [Int] = [], isRendering: Bool = false, _ change: (inout JobFacts) -> Void = { _ in }
    ) -> Entry {
        let at = Self.start.addingTimeInterval(Double(id - 1000))
        var facts = JobFacts(
            id: JobID(id), phase: isRendering ? .rendering(breakFor: nil) : .waiting, workload: workload,
            placedAt: at, waitingSince: at, memoryNeed: Self.gb, memoryUsed: isRendering ? Self.gb : 0,
            forecast: rest.map { .seconds(($0.lowerBound + $0.upperBound) / 2) } ?? .unknown,
            canBreak: frame != nil, waitsFor: Set(after.map { JobID($0) }))
        change(&facts)
        return Entry(facts: facts, work: .init(rest: rest, frame: frame, began: isRendering ? at : nil))
    }

    /// When each job is done, in seconds from now. A job that nobody can say it for is missing.
    private func ends(
        _ jobs: [Entry], places: Int = 1, stuck: [Int] = [], outside: Int = 0,
        leftOver: [FinishPlan.LeftOver] = [], fromBefore: [ProgramFromBefore] = [],
        hours: FinishPlan.Hours? = nil
    ) -> [Int: ClosedRange<Double>] {
        var limits = Limits()
        limits.graphicsJobs = places
        let snapshot = QueueSnapshot(
            now: Self.start,
            mac: MacState(
                totalMemory: 128 * Self.gb, freeMemory: 100 * Self.gb, outsideGraphicsJobs: outside),
            limits: limits, jobs: jobs.map(\.facts), standingStill: Set(stuck.map { JobID($0) }),
            fromBefore: fromBefore)
        let plan = FinishPlan(
            snapshot, Dictionary(uniqueKeysWithValues: jobs.map { ($0.facts.id, $0.work) }),
            leftOver: leftOver, hours: hours)
        return Dictionary(
            uniqueKeysWithValues: plan.finish.map { id, finish in
                func seconds(_ date: Date) -> Double {
                    (date.timeIntervalSince(Self.start) * 10).rounded() / 10
                }
                return (id.number, seconds(finish.lowerBound)...seconds(finish.upperBound))
            })
    }

    @Test("GPU jobs come one after the other, and CPU jobs run beside them")
    func order() {
        #expect(
            ends([job(1, 10...20), job(2, 30...40), job(3, 5...6, .cpu)])
                == [1: 10...20, 2: 40...60, 3: 5...6])
    }

    @Test("With two places, the next job takes the one that is free first")
    func twoPlaces() {
        let jobs = [job(1, 100...100), job(2, 10...10), job(3, 20...20), job(4, 5...5)]
        #expect(ends(jobs, places: 2) == [1: 100...100, 2: 10...10, 3: 30...30, 4: 35...35])
    }

    @Test("With more rendering than the limit allows now, nobody gets in before there is room again")
    func overTheLimit() {
        let jobs = [
            job(1, 50...50, isRendering: true), job(2, 9...9, isRendering: true), job(3, 1...1),
        ]
        #expect(ends(jobs) == [1: 50...50, 2: 9...9, 3: 51...51])
        // One that can pause makes room after its frame, and goes on when the older one is done.
        let able = [
            job(1, 50...50, isRendering: true), job(2, 40...40, frame: 10, isRendering: true),
        ]
        #expect(ends(able) == [1: 50...50, 2: 80...80])
    }

    @Test("A quick job goes in at the next break, and the long render is done that much later")
    func quickJob() {
        let jobs = [job(1, 7200...7200, frame: 60, isRendering: true), job(2, 100...100, frame: 50)]
        #expect(ends(jobs) == [1: 7300...7300, 2: 160...160])
    }

    @Test("A job after another one starts when that one is done, wherever it is in line, and others pass it")
    func dependencies() {
        let jobs = [
            job(1, 10...10, after: [2]), job(2, 50...60, .cpu), job(3, 10...10, .cpu, after: [9]),
            job(4, 20...20),
        ]
        #expect(ends(jobs) == [1: 60...70, 2: 50...60, 3: 10...10, 4: 20...20])
    }

    @Test("Behind something that nobody can foresee, there is no finish time")
    func unknown() {
        #expect(ends([job(1, nil), job(2, 10...10), job(3, 5...5, .cpu)]) == [3: 5...5])
        #expect(
            ends([job(1, nil), job(2, 10...10), job(3, 10...10)], places: 2) == [2: 10...10, 3: 20...20])
        #expect(ends([job(1, 9...9, after: [7]), job(2, 10...10)], stuck: [7]) == [2: 10...10])
        #expect(ends([job(1, 9...9, after: [2]), job(2, 9...9, after: [1])]).isEmpty)
        #expect(ends([job(1, 9...9), job(2, 9...9, .cpu)], outside: 1) == [2: 9...9])
        // Nobody knows its memory, so it waits until nothing else runs.
        let unmeasured = [
            job(1, 7200...7200, isRendering: true), job(2, 600...600, .cpu) { $0.memoryNeed = nil },
        ]
        #expect(ends(unmeasured) == [1: 7200...7200, 2: 7800...7800])
    }

    @Test("A job that somebody pauses or stops gives its place away after its frame, and has no finish time")
    func leaving() {
        var first = job(1, 500...500, frame: 20, isRendering: true)
        let others = [job(2, 10...10), job(3, 5...5, .cpu, after: [1])]
        first.work.leaves = .pauses
        #expect(ends([first] + others) == [2: 30...30], "what waits for it waits until somebody resumes it")
        first.work.leaves = .ends
        #expect(ends([first] + others) == [2: 30...30, 3: 25...25])
        first.work.untilFrameEnd = 2
        #expect(ends([first] + others) == [2: 12...12, 3: 7...7], "most of the frame is done")
    }

    @Test("A program from before a restart keeps its place until it ends, and then lets others go on")
    func leftOver() {
        let script = FinishPlan.LeftOver(id: JobID(9), rest: 40...50, usesGPU: true)
        #expect(ends([job(1, 10...10)], outside: 1, leftOver: [script]) == [1: 50...60, 9: 40...50])
        let after = [job(1, 10...10, .cpu, after: [9])]
        #expect(ends(after, stuck: [9], outside: 1, leftOver: [script])[1] == 50...60)
        let unknown = FinishPlan.LeftOver(id: JobID(9), rest: nil, usesGPU: true)
        #expect(ends([job(1, 10...10)], outside: 1, leftOver: [unknown]).isEmpty)
        // The memory it still needs keeps others waiting, and comes back with its end.
        let large = job(1, 10...10, .cpu) { $0.memoryNeed = 60 * Self.gb }
        let program = ProgramFromBefore(job: JobID(9), memoryNeed: 50 * Self.gb, memoryUsed: Self.gb)
        #expect(ends([large], leftOver: [script], fromBefore: [program])[1] == 50...60)
        #expect(ends([large], leftOver: [script])[1] == 10...10)
    }

    @Test("Long renders keep to their hours, short ones go ahead, and the last part of a long one runs on")
    func hours() {
        // Open from 1000 to 2000 seconds, and again from 11,000.
        let start = Self.start
        let hours = FinishPlan.Hours(longRender: 100) { date in
            let now = date.timeIntervalSince(start)
            return 1000..<2000 ~= now || now >= 11_000
        } nextChange: { date in
            let now = date.timeIntervalSince(start)
            return start.addingTimeInterval([1000, 2000, 11_000].first { $0 > now } ?? 1_000_000)
        }
        #expect(
            ends([job(1, 500...500), job(2, 30...30), job(3, 40...40)], hours: hours)
                == [1: 1500...1500, 2: 30...30, 3: 70...70])
        // It has 950 seconds within the hours, and then only what may run on.
        #expect(ends([job(1, 1050...1050, frame: 10)], hours: hours) == [1: 2050...2050])
        // This one has to pause after its frame when they are over, and the short one goes in meanwhile.
        let script = FinishPlan.LeftOver(id: JobID(3), rest: 2050...2050, usesGPU: false)
        let night = ends(
            [job(1, 3000...3000, frame: 10), job(2, 90...90, after: [3])], stuck: [3], leftOver: [script],
            hours: hours)
        #expect(night[1] == 12_990...12_990 && night[3] == 2050...2050)
    }

    @Test("It always comes to an end, also with a queue that never does")
    func ends() {
        let clock = ContinuousClock()
        let jobs = (1...60).map { job($0, 1e7...2e7, frame: 1, isRendering: $0 == 1) }
        #expect(clock.measure { _ = ends(jobs) } < .seconds(20))
    }
}
