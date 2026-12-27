import Foundation
import Testing

@testable import BullpenCore

private let gb: Int64 = 1 << 30
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func job(
    _ id: Int, _ phase: JobFacts.Phase = .waiting, _ placement: Placement = .automatic,
    workload: Workload = .graphics, waited: Double = 0, placedAt: Double = 0, front: Double? = nil,
    needs: Int64? = 4, uses: Int64 = 0, _ forecast: Forecast = .seconds(3600), loading: Double = 20,
    breaks: Bool = true, given: Double = 0, after: Set<JobID> = [], disk: Int64? = nil, inHours: Bool = true
) -> JobFacts {
    JobFacts(
        id: JobID(id), phase: phase, workload: workload, placement: placement,
        placedAt: start.addingTimeInterval(placedAt), waitingSince: start.addingTimeInterval(-waited),
        frontSince: front.map { start.addingTimeInterval(-$0) }, memoryNeed: needs.map { $0 * gb },
        memoryUsed: uses * gb, forecast: forecast, loadingTime: loading, canBreak: breaks,
        quickTimeGiven: given, waitsFor: after, freeDisk: disk, isWithinSetHours: inHours)
}

private func decide(
    _ jobs: [JobFacts], free: Int64 = 40, outside: Int = 0, hold: MacHold? = nil,
    order: LineOrder = .automatic,
    limits: Limits = Limits()
) -> Scheduler.Decision {
    Scheduler.decide(
        QueueSnapshot(
            now: start,
            mac: MacState(
                totalMemory: 48 * gb, freeMemory: free * gb, outsideGraphicsJobs: outside, hold: hold),
            limits: limits, order: order, jobs: jobs))
}

private let rendering = JobFacts.Phase.rendering(breakAsked: false)

@Suite("Who may start")
struct StartTests {
    @Test("One graphics job at a time, and the longest waiting goes first")
    func oneGraphicsJob() {
        let decision = decide([job(1), job(2, waited: 60), job(3)])
        #expect(decision.start == [JobID(2)])
        #expect(decision.waiting == [JobID(1): .turn(after: JobID(2)), JobID(3): .turn(after: JobID(2))])
        #expect(decision.line == [2, 1, 3].map(JobID.init))
    }

    @Test("A processor job fits beside a render")
    func beside() {
        let decision = decide([job(1, rendering, uses: 4), job(2, workload: .processor)])
        #expect(decision.start == [JobID(2)])
    }

    @Test("Renders started outside Bullpen hold the graphics chip")
    func outside() {
        let decision = decide([job(1)], outside: 1)
        #expect(decision.start.isEmpty && decision.breaks.isEmpty)
        #expect(decision.waiting[JobID(1)] == .outsideRender)
    }

    @Test("Counts memory a render has yet to take")
    func growingMemory() {
        // 30 free, 8 kept, and the render still needs 12 more. That leaves 10.
        let decision = decide(
            [job(1, rendering, needs: 14, uses: 2), job(2, workload: .processor, needs: 11)], free: 30)
        #expect(decision.waiting[JobID(2)] == .memory(needs: 11 * gb, available: 10 * gb))
    }

    @Test("An unmeasured job runs alone")
    func unmeasured() {
        #expect(decide([job(1, needs: nil)]).start == [JobID(1)])
        let beside = decide([job(1, rendering, uses: 4), job(2, workload: .processor, needs: nil)])
        #expect(beside.waiting[JobID(2)] == .mustRunAlone(running: JobID(1)))
        let during = decide([job(1, rendering, needs: nil), job(2, workload: .processor)])
        #expect(during.waiting[JobID(2)] == .beingMeasured(JobID(1)))
    }

    @Test("A job too big for this Mac says so and holds nobody up")
    func tooBig() {
        let decision = decide([job(1, waited: 9999, front: 9999, needs: 60), job(2)])
        #expect(decision.waiting[JobID(1)] == .tooBig(needs: 60 * gb, most: 40 * gb))
        #expect(decision.start == [JobID(2)])
    }

    @Test("Each job's own reasons come first")
    func ownReasons() {
        let decision = decide([
            job(1, .waiting, .byHand(.hold)), job(2, after: [JobID(1)]), job(3, disk: 10_000_000_000),
            job(4, inHours: false), job(5),
        ])
        #expect(decision.start == [JobID(5)])
        #expect(decision.waiting[JobID(1)] == .onHold)
        #expect(decision.waiting[JobID(2)] == .jobs([JobID(1)]))
        #expect(decision.waiting[JobID(3)] == .disk(free: 10_000_000_000, lowest: 50_000_000_000))
        #expect(decision.waiting[JobID(4)] == .setHours)
    }

    @Test("Nothing starts while the Mac is on hold")
    func macHold() {
        let decision = decide([job(1), job(2, .waiting, .first)], hold: .battery(percent: 20))
        #expect(decision.start.isEmpty)
        #expect(decision.waiting.values.allSatisfy { $0 == .mac(.battery(percent: 20)) })
    }

    @Test("Smaller jobs go around the front, but only for so long")
    func patience() {
        func jobs(_ front: Double) -> [JobFacts] {
            [
                job(1, rendering, workload: .processor, needs: 10, uses: 10),
                job(2, workload: .processor, waited: 9000, front: front, needs: 36),
                job(3, workload: .processor, needs: 5),
            ]
        }
        let early = decide(jobs(60), free: 38)
        #expect(early.start == [JobID(3)] && early.front == JobID(2))
        let late = decide(jobs(1800), free: 38)
        #expect(late.start.isEmpty && late.waiting[JobID(3)] == .roomKeptFor(JobID(2)))
    }

    @Test("Room isn't kept when the running render will give it back")
    func returningMemory() {
        let decision = decide(
            [
                job(1, rendering, needs: 20, uses: 20, breaks: false),
                job(2, waited: 9000, front: 9000, needs: 20),
                job(3, workload: .processor, needs: 5),
            ], free: 28)
        #expect(decision.start == [JobID(3)])
    }
}

@Suite("Priority and breaks")
struct PriorityTests {
    @Test("By hand, then Go first, then Automatic, then Background")
    func order() {
        let decision = decide(
            [
                job(1, .waiting, .background, waited: 900), job(2, waited: 500), job(3, .waiting, .first),
                job(4, .waiting, .byHand(.next), placedAt: 1), job(5, .waiting, .byHand(.next), placedAt: 2),
                job(6, .waiting, .byHand(.after(JobID(2)))), job(7, waited: 100),
            ], outside: 1)
        #expect(decision.line == [5, 4, 3, 2, 6, 7, 1].map(JobID.init))
    }

    @Test("A quick job goes in between frames of a long one")
    func quickBreak() {
        let decision = decide([job(1, rendering, uses: 4), job(2, .waiting, .automatic, .seconds(60))])
        #expect(decision.breaks == [JobID(1): JobID(2)])
        #expect(decision.waiting[JobID(2)] == .nextBreak(of: JobID(1)))
    }

    @Test("A quick job starts before the paused render, which then carries on")
    func guestThenHost() {
        let paused = job(1, .onBreak(loaded: true), uses: 4)
        let during = decide([paused, job(2, .waiting, .automatic, .seconds(60))])
        #expect(during.start == [JobID(2)] && during.guests == [JobID(2): JobID(1)])
        #expect(during.waiting[JobID(1)] == .onBreak(for: JobID(2)))
        #expect(decide([paused, job(3, waited: 9999)]).start == [JobID(1)])
    }

    @Test(
        "No break when it isn't worth it",
        arguments: [
            job(1, rendering, uses: 4, .seconds(200)),  // almost finished
            job(1, rendering, uses: 4, given: 580),  // share used up
            job(1, rendering, uses: 4, breaks: false),  // refuses breaks
            job(1, rendering, .first, uses: 4),  // more important
        ])
    func noBreak(host: JobFacts) {
        let decision = decide([host, job(2, .waiting, .automatic, .seconds(60))])
        #expect(decision.breaks.isEmpty)
        #expect(decision.waiting[JobID(2)] == .turn(after: JobID(1)))
    }

    @Test("Loading the scene again counts when memory can't hold both")
    func reloadCounts() {
        func jobs(_ loading: Double) -> [JobFacts] {
            [
                job(1, rendering, needs: 30, uses: 30, loading: loading),
                job(2, .waiting, .automatic, needs: 20, .seconds(240)),
            ]
        }
        #expect(decide(jobs(100), free: 18).breaks == [JobID(1): JobID(2)])
        #expect(decide(jobs(400), free: 18).breaks.isEmpty)
        let paused = decide(
            [
                job(1, .onBreak(loaded: true), needs: 30, uses: 30, loading: 100),
                job(2, .waiting, .automatic, needs: 20, .seconds(240)),
            ], free: 18)
        #expect(paused.start.isEmpty)
        #expect(paused.close == [JobID(1): JobID(2)] && paused.waiting[JobID(2)] == .closing(JobID(1)))
    }

    @Test("An unknown job that can be split gets one trial frame")
    func trial() {
        #expect(
            decide([job(1, rendering, uses: 4), job(2, .waiting, .automatic, .needsTrial)]).breaks.count == 1)
        let decision = decide([
            job(1, .onBreak(loaded: true), uses: 4), job(2, .waiting, .automatic, .needsTrial),
        ])
        #expect(decision.start == [JobID(2)] && decision.trials == [JobID(2)])
        #expect(decide([job(1, rendering, uses: 4), job(2, .waiting, .automatic, .unknown)]).breaks.isEmpty)
    }

    @Test("Go first pauses a render, next in line waits for it")
    func firstAndNext() {
        let running = job(1, rendering, uses: 4)
        #expect(decide([running, job(2, .waiting, .first)]).breaks == [JobID(1): JobID(2)])
        #expect(decide([running, job(2, .waiting, .byHand(.next))]).breaks.isEmpty)
        #expect(
            decide([job(1, .onBreak(loaded: true), uses: 4), job(2, .waiting, .byHand(.next))]).start == [
                JobID(1)
            ])
    }

    @Test("A background render gives way to any other job")
    func background() {
        let decision = decide([job(1, rendering, .background, uses: 4), job(2)])
        #expect(decision.breaks == [JobID(1): JobID(2)])
        #expect(decide([job(1, .onBreak(loaded: true), .background, uses: 4), job(2)]).start == [JobID(2)])
        #expect(
            decide([job(1, rendering, .background, uses: 4), job(2, .waiting, .background)]).breaks.isEmpty)
    }

    @Test("In the order added, nothing passes and nothing is interrupted")
    func asAdded() {
        let decision = decide(
            [job(1, rendering, uses: 4), job(2, waited: 60), job(3, .waiting, .first, workload: .processor)],
            order: .asAdded)
        #expect(decision.start.isEmpty && decision.breaks.isEmpty)
        #expect(decision.waiting[JobID(3)] == .turn(after: JobID(2)))
    }

    @Test("Jobs placed behind each other still get a turn")
    func placementLoop() {
        let decision = decide([
            job(1, .waiting, .byHand(.after(JobID(2)))), job(2, .waiting, .byHand(.after(JobID(1)))),
        ])
        #expect(decision.start.count == 1 && Set(decision.line).count == 2)
    }
}

@Suite("Words")
struct WaitReasonTests {
    @Test("Reasons read as plain sentences")
    func sentences() {
        #expect(
            WaitReason.memory(needs: 18 * gb, available: 15 * gb).sentence()
                == "Needs 18 GB of memory, 15 GB is available")
        #expect(
            WaitReason.turn(after: JobID(12)).sentence { _ in "Opening shot" }
                == "Waits its turn after Opening shot")
        #expect(WaitReason.jobs([JobID(3), JobID(4)]).sentence() == "Waits for job 3 and job 4")
        #expect(
            WaitReason.disk(free: 9_500_000_000, lowest: 50_000_000_000).sentence()
                == "Its disk has 9.5 GB free, and the lowest limit is 50 GB")
    }
}
