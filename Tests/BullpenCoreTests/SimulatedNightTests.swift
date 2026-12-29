import Foundation
import Testing

@testable import BullpenCore

/// How many nights to try. Set BULLPEN_NIGHTS=4000 after changing the scheduler.
private let nights = ProcessInfo.processInfo.environment["BULLPEN_NIGHTS"].flatMap(UInt64.init) ?? 250

/// Runs whole nights of random jobs against a pretend Mac, and checks the promises after every step.
@Suite("Simulated nights")
struct SimulatedNightTests {
    @Test("The promises hold on random nights", arguments: 0..<nights)
    func night(seed: UInt64) {
        var night = Night(seed: seed)
        night.run()
        #expect(night.broken.isEmpty, "Seed \(seed): \(night.broken.prefix(3).joined(separator: "; "))")
        #expect(night.unfinished.isEmpty, "Seed \(seed) never finished \(night.unfinished)")
    }

    @Test("If everything about the jobs is known, the plan says when they are done")
    func plan() {
        var (all, off) = (0, [String]())
        for seed in 0..<nights / 2 {
            var night = Night(seed: seed)
            night.bringEverythingAtOnce()
            let (plan, start) = (night.plan, night.now)
            night.run()
            for (id, end) in night.ends {
                all += 1
                let real = end.timeIntervalSince(start)
                let said = plan.finish[id].map { $0.upperBound.timeIntervalSince(start) } ?? -1
                if abs(real - said) > 120 + real * 0.02 {
                    off.append("seed \(seed), job \(id): \(Int(real)) s, not \(Int(said))")
                }
            }
        }
        // A few seconds can decide whether a job is still a quick one, and then the rest of the night is another one.
        #expect(off.count * 20 < all, "\(off.count) of \(all): \(off.prefix(5).joined(separator: "; "))")
    }
}

private struct Night {
    struct Work {
        var facts: JobFacts
        var frames: Int
        var frameTime: Double
        var realNeed: Int64
        /// Seconds left on the current frame, after any loading.
        var current = 0.0
        var isTrial = false
        var host: JobID?
        /// The job it stopped for, until that job has started.
        var stoppedFor: JobID?
        var closedForQuickJob = false
    }

    static let gb: Int64 = 1 << 30
    let total: Int64 = 48 * gb
    var random: SeededRandom
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var arriving: [(at: Date, work: Work)] = []
    var work: [JobID: Work] = [:]
    var given: [JobID: [(at: Date, seconds: Double)]] = [:]
    var limits = Limits()
    var broken: [String] = []
    var unfinished: [JobID] { (work.keys + arriving.map(\.work.facts.id)).sorted() }

    init(seed: UInt64) {
        random = SeededRandom(seed: seed)
        limits.graphicsJobs = seed % 4 == 0 ? 2 : 1
        for number in 1...Int.random(in: 3...14, using: &random) {
            let isLong = Int.random(in: 0..<3, using: &random) == 0
            let frames =
                isLong ? Int.random(in: 60...240, using: &random) : Int.random(in: 1...8, using: &random)
            let frameTime = Double.random(in: 5...90, using: &random)
            let need = Int64.random(in: 1...30, using: &random) * Self.gb
            let at = now.addingTimeInterval(Double.random(in: 0...20_000, using: &random))
            let placement: Placement =
                switch Int.random(in: 0..<10, using: &random) {
                case 0: .first
                case 1: .background
                case 2: .byHand(.next)
                case 3: .byHand(.after(JobID(Int.random(in: 1...14, using: &random))))
                default: .automatic
                }
            let facts = JobFacts(
                id: JobID(number),
                workload: Int.random(in: 0..<4, using: &random) == 0 ? .cpu : .gpu,
                placement: placement, placedAt: at, waitingSince: at,
                memoryNeed: Bool.random(using: &random) ? need : nil,
                forecast: [.seconds(Double(frames) * frameTime + 20), .needsTrial, .unknown]
                    .randomElement(using: &random)!,
                loadingTime: 20, canBreak: Int.random(in: 0..<4, using: &random) != 0)
            arriving.append((at, Work(facts: facts, frames: frames, frameTime: frameTime, realNeed: need)))
        }
        arriving.sort { $0.at < $1.at }
    }

    /// No job arrives later, and each one is as long and as big as it says.
    mutating func bringEverythingAtOnce() {
        for index in arriving.indices {
            arriving[index].at = now
            var facts = arriving[index].work.facts
            let work = arriving[index].work
            facts.memoryNeed = work.realNeed
            facts.forecast = .seconds(Double(work.frames) * work.frameTime + facts.loadingTime)
            arriving[index].work.facts = facts
        }
    }

    var plan: FinishPlan {
        let jobs = arriving.map(\.work)
        return FinishPlan(
            QueueSnapshot(
                now: now, mac: MacState(totalMemory: total, freeMemory: total), limits: limits,
                jobs: jobs.map(\.facts)),
            Dictionary(
                uniqueKeysWithValues: jobs.map { work in
                    let rest = Double(work.frames) * work.frameTime + work.facts.loadingTime
                    return (work.facts.id, .init(rest: rest...rest, frame: work.frameTime))
                }))
    }

    var ends: [JobID: Date] = [:]
    var used: Int64 { work.values.reduce(0) { $0 + $1.facts.memoryUsed } }

    mutating func run() {
        for _ in 0..<60_000 {
            if work.isEmpty && arriving.isEmpty { return }
            while let next = arriving.first, next.at <= now {
                work[next.work.facts.id] = next.work
                arriving.removeFirst()
            }
            decideAndApply()
            step()
        }
    }

    mutating func decideAndApply() {
        for id in work.keys {
            let recent = (given[id] ?? []).filter { now.timeIntervalSince($0.at) < limits.quickWindow }
            work[id]!.facts.quickTimeGiven = recent.reduce(0) { $0 + $1.seconds }
        }
        let snapshot = QueueSnapshot(
            now: now, mac: MacState(totalMemory: total, freeMemory: total - used), limits: limits,
            jobs: work.values.map(\.facts))
        let decision = Scheduler.decide(snapshot)
        if decision != Scheduler.decide(snapshot) { broken.append("two answers for one moment") }
        check(decision)

        for id in work.keys where work[id]!.facts.isRendering {
            work[id]!.facts.phase = .rendering(breakFor: decision.breaks[id])
        }
        for (id, guest) in decision.close {
            work[id]!.closedForQuickJob = work[guest]!.facts.placement == .automatic
            work[id]!.facts.phase = .onBreak(loaded: false)
            work[id]!.facts.memoryUsed = 0
        }
        for id in decision.start {
            var job = work[id]!
            let loaded = job.facts.phase == .onBreak(loaded: true)
            job.host = decision.guests[id]
            job.facts.guestOf = job.host
            job.isTrial = decision.trials.contains(id)
            job.stoppedFor = nil
            if job.facts.phase == .waiting {
                for host in work.keys { work[host]!.stoppedFor = nil }
            }
            if job.closedForQuickJob, !loaded { given[id, default: []].append((now, job.facts.loadingTime)) }
            job.closedForQuickJob = false
            job.current = job.frameTime + (loaded ? 0 : job.facts.loadingTime)
            job.facts.phase = .rendering(breakFor: nil)
            // Programs grow into their memory while the first frame is drawn.
            job.facts.memoryUsed = max(job.facts.memoryUsed, job.realNeed / 4)
            work[id] = job
        }
        for id in work.keys {
            if id == decision.front {
                work[id]!.facts.frontSince = work[id]!.facts.frontSince ?? now
            } else {
                work[id]!.facts.frontSince = nil
            }
        }
    }

    mutating func check(_ decision: Scheduler.Decision) {
        let started = Set(decision.start)
        if !started.isDisjoint(with: decision.close.keys) {
            broken.append("told a program to close and to start")
        }
        let running = work.values.filter { $0.facts.isRendering || started.contains($0.facts.id) }
        if running.count(where: { $0.facts.workload == .gpu }) > limits.graphicsJobs {
            broken.append("over the graphics limit")
        }
        if running.count > 1, running.contains(where: { $0.facts.memoryNeed == nil }) {
            broken.append("an unmeasured job didn't run alone")
        }
        let paused = work.values.filter { $0.facts.isOnBreak && !started.contains($0.facts.id) }
        let held = running.reduce(Int64(0)) { $0 + ($1.facts.memoryNeed ?? 0) }
        let open = paused.filter { decision.close[$0.facts.id] == nil }.reduce(Int64(0)) {
            $0 + $1.facts.memoryUsed
        }
        if !started.isEmpty, running.allSatisfy({ $0.facts.memoryNeed != nil }),
            held + open > total - limits.memoryToKeepFree
        {
            broken.append("over the memory limit")
        }
        for job in work.values where !job.facts.isRendering {
            let id = job.facts.id
            if started.contains(id) == (decision.waiting[id] != nil) {
                broken.append("job \(id) has no clear answer")
            }
        }
        // A break has to be used by someone: the job it was for, or a better one that turned up meanwhile.
        let usesBreak = started.contains { work[$0]!.facts.phase == .waiting }
        for job in work.values where !usesBreak {
            guard let guest = job.stoppedFor, work[guest] != nil else { continue }
            if started.contains(guest) || work[guest]!.facts.isRendering { continue }
            if started.contains(job.facts.id) {
                broken.append("job \(job.facts.id) stopped for \(guest) for nothing")
            }
        }
        if used > total { broken.append("more memory in use than the Mac has") }
        for job in work.values where job.facts.quickTimeGiven > limits.quickShare + 1 {
            broken.append("quick jobs took \(Int(job.facts.quickTimeGiven)) s from job \(job.facts.id)")
        }
    }

    /// Moves time to the next frame that finishes or job that arrives, at most 30 seconds.
    mutating func step() {
        let running = work.values.filter(\.facts.isRendering)
        var delta = min(30, running.map(\.current).min() ?? 30)
        if let next = arriving.first { delta = min(delta, max(0.001, next.at.timeIntervalSince(now))) }
        now += delta
        for host in Set(running.compactMap(\.host)) where work[host]?.facts.isOnBreak == true {
            given[host, default: []].append((now, delta))
        }
        for var job in running {
            let id = job.facts.id
            job.current -= delta
            guard job.current <= 0.0005 else {
                work[id] = job
                continue
            }
            job.frames -= 1
            job.facts.memoryNeed = job.realNeed
            job.facts.memoryUsed = job.realNeed
            job.facts.forecast = .seconds(Double(job.frames) * job.frameTime)
            if job.frames == 0 {
                work[id] = nil
                ends[id] = now
                continue
            }
            if case .rendering(let guest?) = job.facts.phase {
                job.facts.phase = .onBreak(loaded: true)
                job.stoppedFor = guest
                job.host = nil
                job.facts.guestOf = nil
            } else if job.isTrial {
                job.facts.phase = .waiting
                job.facts.forecast = .seconds(Double(job.frames) * job.frameTime + job.facts.loadingTime)
                job.facts.memoryUsed = 0
                job.isTrial = false
                job.host = nil
                job.facts.guestOf = nil
            } else {
                job.current = job.frameTime
            }
            work[id] = job
        }
    }
}
