import Foundation
import Testing

@testable import BullpenCore

private let gb: Int64 = 1 << 30
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func job(
    _ id: Int, _ phase: JobFacts.Phase = .waiting, _ placement: Placement = .automatic,
    workload: Workload = .gpu, waited: Double = 0, placedAt: Double = 0, front: Double? = nil,
    needs: Int64? = 4, uses: Int64 = 0, _ forecast: Forecast = .seconds(3600), loading: Double = 20,
    breaks: Bool = true, given: Double = 0, guestOf: JobID? = nil, after: Set<JobID> = [], disk: Int64? = nil,
    inHours: Bool = true
) -> JobFacts {
    JobFacts(
        id: JobID(id), phase: phase, workload: workload, placement: placement,
        placedAt: start.addingTimeInterval(placedAt), waitingSince: start.addingTimeInterval(-waited),
        frontSince: front.map { start.addingTimeInterval(-$0) }, memoryNeed: needs.map { $0 * gb },
        memoryUsed: uses * gb, forecast: forecast, loadingTime: loading, canBreak: breaks,
        quickTimeGiven: given, guestOf: guestOf, waitsFor: after, freeDisk: disk, isWithinSetHours: inHours)
}

private func decide(
    _ jobs: [JobFacts], free: Int64 = 40, outside: Int = 0, hold: MacHold? = nil,
    order: LineOrder = .automatic,
    limits: Limits = Limits(), fromBefore: [ProgramFromBefore] = []
) -> Scheduler.Decision {
    Scheduler.decide(
        QueueSnapshot(
            now: start,
            mac: MacState(
                totalMemory: 48 * gb, freeMemory: free * gb, outsideGraphicsJobs: outside, hold: hold),
            limits: limits, order: order, jobs: jobs, fromBefore: fromBefore))
}

private let rendering = JobFacts.Phase.rendering(breakFor: nil)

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
        let decision = decide([job(1, rendering, uses: 4), job(2, workload: .cpu)])
        #expect(decision.start == [JobID(2)])
    }

    @Test("A program from before a restart counts with its memory, like one that renders now")
    func beforeRestart() {
        func waiting(_ needs: Int64?, beside need: Int64?, free: Int64 = 40) -> WaitReason? {
            let program = ProgramFromBefore(
                job: JobID(9), memoryNeed: need.map { $0 * gb }, memoryUsed: 2 * gb)
            let job = job(1, workload: .cpu, needs: needs)
            return decide([job], free: free, fromBefore: [program]).waiting[JobID(1)]
        }
        // 40 GB are free, 8 stay free, and the program takes 18 more.
        #expect(waiting(14, beside: 20) == nil)
        #expect(waiting(15, beside: 20) == .memory(needs: 15 * gb, available: 14 * gb))
        #expect(waiting(nil, beside: 20) == .mustRunAlone(running: JobID(9)))
        #expect(waiting(1, beside: nil) == .beingMeasured(JobID(9)))
        #expect(waiting(1, beside: 1) == nil, "it takes more than anybody thought, and nothing is owed")
    }

    @Test("Renders started outside Bullpen count toward the GPU limit")
    func outside() {
        let decision = decide([job(1)], outside: 1)
        #expect(decision.start.isEmpty && decision.breaks.isEmpty)
        #expect(decision.waiting[JobID(1)] == .outsideRender)
        // It is in the way of a quick job too, which could go between two frames otherwise.
        let quick = [job(1, rendering, uses: 4), job(2, .waiting, .automatic, .seconds(5))]
        #expect(decide(quick).waiting[JobID(2)] != .outsideRender)
        let beside = decide(quick, outside: 1)
        #expect(beside.breaks.isEmpty && beside.waiting[JobID(2)] == .outsideRender)
    }

    @Test("Counts memory a render has yet to take")
    func growingMemory() {
        // 30 free, 8 kept, and the render still needs 12 more. That leaves 10.
        let decision = decide(
            [job(1, rendering, needs: 14, uses: 2), job(2, workload: .cpu, needs: 11)], free: 30)
        #expect(decision.waiting[JobID(2)] == .memory(needs: 11 * gb, available: 10 * gb))
    }

    @Test("An unmeasured job runs alone")
    func unmeasured() {
        #expect(decide([job(1, needs: nil)]).start == [JobID(1)])
        let beside = decide([job(1, rendering, uses: 4), job(2, workload: .cpu, needs: nil)])
        #expect(beside.waiting[JobID(2)] == .mustRunAlone(running: JobID(1)))
        let during = decide([job(1, rendering, needs: nil), job(2, workload: .cpu)])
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
                job(1, rendering, workload: .cpu, needs: 10, uses: 10),
                job(2, workload: .cpu, waited: 9000, front: front, needs: 36),
                job(3, workload: .cpu, needs: 5),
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
                job(3, workload: .cpu, needs: 5),
            ], free: 28)
        #expect(decision.start == [JobID(3)])
    }
}

@Suite("Priority and breaks")
struct PriorityTests {
    @Test("Go first, then next in line, then Automatic, then Background")
    func order() {
        let decision = decide(
            [
                job(1, .waiting, .background, waited: 900), job(2, waited: 500), job(3, .waiting, .first),
                job(4, .waiting, .byHand(.next), placedAt: 1), job(5, .waiting, .byHand(.next), placedAt: 2),
                job(6, .waiting, .byHand(.after(JobID(2)))), job(7, waited: 100),
            ], outside: 1)
        #expect(decision.line == [3, 5, 4, 2, 6, 7, 1].map(JobID.init))
    }

    @Test("A quick job runs between frames of a long one")
    func quickBreak() {
        let decision = decide([job(1, rendering, uses: 4), job(2, .waiting, .automatic, .seconds(60))])
        #expect(decision.breaks == [JobID(1): JobID(2)])
        #expect(decision.waiting[JobID(2)] == .nextBreak(of: JobID(1)))
    }

    @Test("A quick job starts before the paused render, which then resumes")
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
            [job(1, rendering, uses: 4), job(2, waited: 60), job(3, .waiting, .first, workload: .cpu)],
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

/// A break has to be worth it: the job it is for starts, and nobody loses their room.
@Suite("Breaks that pay off")
struct WorthwhileBreakTests {
    /// What the queue looks like once a render has stopped for its break.
    private func afterBreak(_ jobs: [JobFacts], free: Int64) -> Scheduler.Decision {
        decide(
            jobs.map { job in
                var job = job
                if job.phase != .waiting { job.phase = .onBreak(loaded: true) }
                return job
            }, free: free)
    }

    @Test("A break for another kind of job is really used")
    func breakAcrossWorkloads() {
        let jobs = [
            job(1, rendering, workload: .cpu, needs: 30, uses: 30),
            job(2, .waiting, .automatic, needs: 20, .seconds(60)),
        ]
        #expect(decide(jobs, free: 18).breaks == [JobID(1): JobID(2)])
        let next = afterBreak(jobs, free: 18)
        #expect(next.start.isEmpty && next.close == [JobID(1): JobID(2)])
        #expect(next.waiting[JobID(1)] == .onBreak(for: JobID(2)))
    }

    @Test("A job placed behind a background render waits for it")
    func afterBackground() {
        let decision = decide([
            job(1, rendering, .background, uses: 4), job(2, .waiting, .byHand(.after(JobID(1)))),
        ])
        #expect(decision.breaks.isEmpty && decision.waiting[JobID(2)] == .turn(after: JobID(1)))
    }

    @Test("A stream of small jobs can't starve one that must run alone")
    func unmeasuredFront() {
        func small(front: Double) -> Scheduler.Decision {
            decide([
                job(1, rendering, workload: .cpu, uses: 4, breaks: false),
                job(2, waited: 9000, front: front, needs: nil), job(3, workload: .cpu, needs: 2),
            ])
        }
        #expect(small(front: 60).start == [JobID(3)])
        #expect(small(front: 1800).waiting[JobID(3)] == .roomKeptFor(JobID(2)))
    }

    @Test("Paused programs close before an unmeasured job starts")
    func unmeasuredBesidePaused() {
        let decision = decide(
            [job(1, .onBreak(loaded: true), needs: 38, uses: 38), job(2, .waiting, .first, needs: nil)],
            free: 10)
        #expect(decision.start.isEmpty && decision.close == [JobID(1): JobID(2)])
        #expect(
            decide([job(1, .onBreak(loaded: false), needs: 38), job(2, .waiting, .first, needs: nil)]).start
                == [JobID(2)])
    }

    @Test("Nobody else takes room that a closing program is freeing")
    func closingRoom() {
        let decision = decide(
            [
                job(1, .onBreak(loaded: true), needs: 25, uses: 25), job(2, .waiting, .first, needs: 30),
                job(3, workload: .cpu, needs: 12, breaks: false),
            ], free: 23)
        #expect(decision.close == [JobID(1): JobID(2)] && decision.start.isEmpty)
        #expect(decision.waiting[JobID(3)] == .roomKeptFor(JobID(2)))
    }

    @Test("Nobody else takes room that a coming break is for")
    func pendingBreakRoom() {
        let decision = decide(
            [
                job(1, .rendering(breakFor: JobID(2)), needs: 20, uses: 20),
                job(2, .waiting, .first, needs: 38),
                job(3, workload: .cpu, needs: 5),
            ], free: 28)
        #expect(decision.breaks == [JobID(1): JobID(2)] && decision.start.isEmpty)
    }

    @Test("A paused job doesn't close itself, and carrying on takes nothing new")
    func selfClosing() {
        let decision = decide([job(1, .onBreak(loaded: true), needs: 36, uses: 36)], free: 7)
        #expect(decision.close.isEmpty && decision.start == [JobID(1)])
    }

    @Test("Go first gets its room from paused programs and from several renders")
    func roomFromSeveral() {
        let paused = decide(
            [
                job(1, .onBreak(loaded: true), .background, needs: 20, uses: 20),
                job(2, rendering, needs: 10, uses: 10),
                job(3, .waiting, .first, needs: 25),
            ], free: 18)
        #expect(paused.breaks == [JobID(2): JobID(3)])
        let several = decide(
            [
                job(1, rendering, needs: 4, uses: 4),
                job(2, rendering, workload: .cpu, needs: 20, uses: 20),
                job(3, .waiting, .first, needs: 30),
            ], free: 24)
        #expect(several.breaks == [JobID(1): JobID(3), JobID(2): JobID(3)])
    }

    @Test("Renders that stop for the same job all stay stopped")
    func stoppingTogether() {
        let decision = decide(
            [
                job(1, .onBreak(loaded: true), needs: 24, uses: 24),
                job(2, .rendering(breakFor: JobID(3)), workload: .cpu, needs: 14, uses: 14),
                job(3, .waiting, .first, workload: .cpu, needs: 28),
            ], free: 10)
        #expect(decision.start.isEmpty && decision.breaks == [JobID(2): JobID(3)])
        #expect(decision.waiting[JobID(1)] == .onBreak(for: JobID(3)))
    }

    @Test("A render doesn't stop for a job whose room is kept for another")
    func keptRoomAndBreaks() {
        let decision = decide(
            [
                job(1, rendering, workload: .cpu, needs: 20, uses: 20, breaks: false),
                job(2, rendering, .background, uses: 4), job(3, waited: 9000, front: 9000, needs: 30),
                job(4, waited: 10, needs: 4),
            ], free: 24)
        #expect(decision.breaks.isEmpty)
    }

    @Test("A break doesn't reset the patience of the job at the front")
    func patienceDuringBreak() {
        let decision = decide(
            [
                job(1, .onBreak(loaded: true), needs: 10, uses: 10),
                job(4, rendering, needs: 2, uses: 2, .seconds(60), guestOf: JobID(1)),
                job(2, workload: .cpu, waited: 9000, front: 9000, needs: 38),
                job(3, workload: .cpu, needs: 5),
            ], free: 36)
        #expect(decision.front == JobID(2))
        #expect(decision.waiting[JobID(3)] == .roomKeptFor(JobID(2)))
    }

    @Test("Only the job that runs next says so")
    func honestReasons() {
        let first = decide([
            job(1, rendering, uses: 4), job(2, .waiting, .first, waited: 9), job(3, .waiting, .first),
        ])
        #expect(first.waiting[JobID(2)] == .nextBreak(of: JobID(1)))
        #expect(first.waiting[JobID(3)] == .turn(after: JobID(2)))
    }

    @Test("A quick job doesn't interrupt another quick job")
    func guestsFinish() {
        let decision = decide([
            job(1, .onBreak(loaded: true), uses: 4),
            job(2, rendering, uses: 4, .needsTrial, guestOf: JobID(1)),
            job(3, .waiting, .automatic, .seconds(60)),
        ])
        #expect(decision.breaks.isEmpty)
    }

    @Test("A paused program that can't resume gives its memory back")
    func pausedOutsideHours() {
        let decision = decide(
            [job(1, .onBreak(loaded: true), needs: 30, uses: 30, inHours: false), job(2, needs: 20)], free: 18
        )
        #expect(decision.close == [JobID(1): JobID(2)])
    }

    @Test("Behind a job on hold means waiting for it")
    func afterHold() {
        let decision = decide([
            job(1, .waiting, .byHand(.hold)), job(2, .waiting, .byHand(.after(JobID(1)))),
            job(3, waited: 9000),
        ])
        #expect(decision.start == [JobID(3)] && decision.waiting[JobID(2)] == .turn(after: JobID(1)))
        #expect(decision.line == [3, 1, 2].map(JobID.init))
    }

    @Test("A quick job waits until the render beside it has been measured")
    func measureFirst() {
        let quick = job(2, .waiting, .automatic, .seconds(60))
        #expect(decide([job(1, rendering, needs: nil, uses: 4), quick]).breaks.isEmpty)
        #expect(decide([job(1, rendering, needs: nil, uses: 4), job(2, .waiting, .first)]).breaks.count == 1)
    }

    @Test("A render that is still loading is counted at its full size")
    func stillLoading() {
        // Once loaded, job 1 has to close for job 2. That and 300 s for the trial are over the share.
        let decision = decide(
            [
                job(1, rendering, needs: 21, uses: 5, given: 283),
                job(2, .waiting, .automatic, workload: .cpu, needs: 21, .needsTrial),
            ], free: 42)
        #expect(decision.breaks.isEmpty)
    }

    @Test("Low memory is explained")
    func lowMemory() {
        #expect(
            decide([job(1, needs: nil)], free: 5).waiting[JobID(1)] == .lowMemory(free: 5 * gb, keep: 8 * gb))
    }
}

@Suite("Words")
struct WaitReasonTests {
    @Test("Reasons use the words of docs/voice.md")
    func sentences() {
        let one = JobID(1)
        let expected: [(WaitReason, String)] = [
            (.onHold, "On hold until you start it"),
            (.mac(.battery(percent: 30)), "Waiting for power. The battery is at 30%"),
            (.mac(.someoneIsUsingIt), "Waiting until the Mac is idle"),
            (.mac(.recoveringFromGPUReset(until: .distantFuture)), "Waiting after a GPU reset"),
            (.mac(.queuePaused), "The queue is paused"),
            (.setHours, "Waiting for the hours set for long renders"),
            (.jobs([JobID(3), JobID(4)]), "Waiting for job 3 and job 4"),
            (
                .disk(free: 9_500_000_000, lowest: 50_000_000_000),
                "Waiting for disk space. 9.5 GB is free, at least 50 GB must stay free"
            ),
            (
                .tooBig(needs: 60 * gb, most: 56 * gb),
                "Can't start. Needs 60 GB of memory. The current limit is 56 GB"
            ),
            (.turn(after: one), "Queued behind job 1"),
            (.outsideRender, "Waiting for a render started outside Bullpen"),
            (
                .memory(needs: 18 * gb, available: 15 * gb),
                "Waiting for 18 GB of memory, 15 GB is available"
            ),
            (
                .lowMemory(free: 5 * gb, keep: 8 * gb),
                "Waiting for memory. 5 GB is free, at least 8 GB must stay free"
            ),
            (.mustRunAlone(running: one), "Runs alone the first time. Waiting for job 1"),
            (.beingMeasured(one), "Waiting for the memory use of job 1 to be measured"),
            (.roomKeptFor(one), "Waiting to leave room for job 1"),
            (.nextBreak(of: one), "Runs after the current frame of job 1"),
            (.closing(one), "Waiting for the program of job 1 to close and free its memory"),
            (.onBreak(for: one), "Paused for job 1"),
        ]
        for (reason, sentence) in expected { #expect(reason.sentence() == sentence) }
        #expect(WaitReason.turn(after: one).sentence { _ in "Opening shot" } == "Queued behind Opening shot")
    }

    @Test("Two amounts that differ never look the same")
    func closeAmounts() {
        #expect(
            WaitReason.memory(needs: 18 * gb, available: 18 * gb - gb / 4).sentence()
                == "Waiting for 18 GB of memory, 17.75 GB is available")
        #expect(
            WaitReason.disk(free: 49_800_000_000, lowest: 50_000_000_000).sentence()
                == "Waiting for disk space. 49.8 GB is free, at least 50 GB must stay free")
    }
}

@Suite("A graphics step inside a processor job")
struct LendingTests {
    /// - Parameter wishes: The jobs, with how long their steps have waited.
    private func decide(_ wishes: [Int: Double], _ jobs: [JobFacts], hold: MacHold? = nil, most: Int = 1) -> (
        lent: Set<JobID>, decision: Scheduler.Decision
    ) {
        var limits = Limits()
        limits.graphicsJobs = most
        let used = jobs.count { $0.isRendering && $0.workload == .gpu }
        return Scheduler.decide(
            lendingTo: wishes.map { .init(job: JobID($0), since: start.addingTimeInterval(-$1)) },
            free: most - used
        ) { lent in
            var jobs = jobs
            for index in jobs.indices where lent.contains(jobs[index].id) { jobs[index].workload = .gpu }
            let snapshot = QueueSnapshot(
                now: start, mac: MacState(totalMemory: 48 * gb, freeMemory: 40 * gb, hold: hold),
                limits: limits, jobs: jobs)
            return (snapshot, Scheduler.decide(snapshot))
        }
    }
    private let outer = job(1, rendering, workload: .cpu)

    @Test("Whoever has waited longer gets the graphics chip, a step or a job in line")
    func inTurn() {
        let step = decide([1: 60], [outer, job(2, waited: 30)])
        #expect(step.lent == [JobID(1)] && step.decision.start.isEmpty)
        let line = decide([1: 30], [outer, job(2, waited: 60)])
        #expect(line.lent.isEmpty && line.decision.start == [JobID(2)])
        let both = decide([1: 30], [outer, job(2, waited: 60)], most: 2)
        #expect(both.lent == [JobID(1)] && both.decision.start == [JobID(2)])
    }

    @Test("It never goes over the limit, or against a hold")
    func limit() {
        #expect(decide([1: 60], [outer, job(2, rendering)]).lent.isEmpty)
        #expect(decide([1: 60], [outer], hold: .queuePaused).lent.isEmpty)
        let two = [outer, job(2, rendering, workload: .cpu)]
        #expect(decide([1: 30, 2: 60], two).lent == [JobID(2)], "the one that has waited longer")
        #expect(decide([1: 30, 2: 60], two, most: 2).lent == [JobID(1), JobID(2)])
    }

    @Test("A job that somebody chose, or one that is on a break, comes first if it can start")
    func chosen() {
        for other in [
            job(2, .waiting, .first), job(2, .waiting, .byHand(.next)), job(2, .onBreak(loaded: true)),
        ] {
            let result = decide([1: 60], [outer, other])
            #expect(result.lent.isEmpty && result.decision.start == [JobID(2)])
        }
    }

    @Test("A job that can't start holds no step back, because it may be waiting for the job around that step")
    func noDeadlock() {
        let unmeasured = job(1, rendering, workload: .cpu, needs: nil)
        #expect(decide([1: 60], [unmeasured, job(2, .waiting, .first)]).lent == [JobID(1)])
        // The second one leaves room for the first, and that one needs the memory of the job around the step.
        let big = job(1, rendering, workload: .cpu, needs: 20, uses: 0)
        let jobs = [big, job(2, .waiting, .first, needs: 30), job(3, .waiting, .byHand(.next))]
        #expect(decide([1: 60], jobs).lent == [JobID(1)])
    }
}
