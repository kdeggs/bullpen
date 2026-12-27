import Foundation
import Testing

@testable import BullpenCore

// These tests are written from the scheduling rules, not from the scheduler. `RuleBook` is a second opinion on
// every decision. Where a rule can be read in two ways, it accepts both.

/// Something a decision got wrong. `rule` groups faults, `detail` says what happened.
private struct Fault: Hashable, CustomStringConvertible {
    var rule: String
    var detail: String
    var description: String { "[\(rule)] \(detail)" }
}

/// Checks one decision against the rules.
private struct RuleBook {
    let snapshot: QueueSnapshot
    let decision: Scheduler.Decision
    let byID: [JobID: JobFacts]
    let started: Set<JobID>
    let place: [JobID: Int]

    init(_ snapshot: QueueSnapshot, _ decision: Scheduler.Decision) {
        self.snapshot = snapshot
        self.decision = decision
        byID = Dictionary(uniqueKeysWithValues: snapshot.jobs.map { ($0.id, $0) })
        started = Set(decision.start)
        place = Dictionary(
            decision.line.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var limits: Limits { snapshot.limits }
    var most: Int64 { snapshot.mac.totalMemory - limits.memoryToKeepFree }
    var rendering: [JobFacts] { snapshot.jobs.filter(\.isRendering) }
    var asked: Set<JobID> { Set(snapshot.jobs.filter { $0.phase == .rendering(breakAsked: true) }.map(\.id)) }
    var idle: [JobFacts] { snapshot.jobs.filter { !$0.isRendering && !started.contains($0.id) } }
    /// What renders once the decision is carried out.
    var busy: Set<JobID> { started.union(rendering.map(\.id)) }

    // MARK: Fitting

    func unfinished(_ job: JobFacts) -> Set<JobID> { job.waitsFor.filter { byID[$0] != nil } }

    /// Whether something other than room keeps the job from running.
    func isBlocked(_ job: JobFacts) -> Bool {
        job.placement == .byHand(.hold) || snapshot.mac.hold != nil || !job.isWithinSetHours
            || !unfinished(job).isEmpty || (job.freeDisk ?? .max) < limits.lowestDiskSpace
            || (job.memoryNeed ?? 0) > most
    }

    private func growth(_ job: JobFacts) -> Int64 { max(0, (job.memoryNeed ?? 0) - job.memoryUsed) }

    /// Memory still free once `running` and, if `strict`, the programs open on a break have taken all they need.
    /// `gone` are programs that have closed.
    func memoryLeft(running: Set<JobID>, gone: Set<JobID> = [], strict: Bool) -> Int64 {
        var left = snapshot.mac.freeMemory - limits.memoryToKeepFree
        for job in snapshot.jobs {
            if gone.contains(job.id) {
                left += job.memoryUsed
            } else if running.contains(job.id) || (strict && job.phase == .onBreak(loaded: true)) {
                left -= growth(job)
            }
        }
        return left
    }

    /// Whether `job` has room next to `others`. `strict` also counts what paused programs may still take, so a
    /// start is wrong if the loose test fails, and a wait is wrong only if the strict one passes.
    func fits(
        _ job: JobFacts, nextTo others: Set<JobID>, gone: Set<JobID> = [], strict: Bool, outside: Bool = true
    ) -> Bool {
        let others = others.subtracting([job.id])
        let gone = gone.subtracting([job.id]).subtracting(others)
        let outsideJobs = outside ? snapshot.mac.outsideGraphicsJobs : 0
        let companions = others.compactMap { byID[$0] }
        if companions.contains(where: { $0.memoryNeed == nil }) { return false }
        if job.memoryNeed == nil {
            if !companions.isEmpty { return false }
            if strict, outsideJobs > 0 { return false }
        }
        if job.workload == .graphics {
            let graphics = companions.count { $0.workload == .graphics } + outsideJobs
            if graphics >= limits.graphicsJobs { return false }
        }
        if job.memoryNeed == nil {
            // The rules only say that it runs alone. Don't insist on a start when the Mac is short of memory.
            return !strict || memoryLeft(running: [], gone: gone, strict: true) > 0
        }
        return memoryLeft(running: others.union([job.id]), gone: gone, strict: strict) >= 0
    }

    func fitsAfterwards(_ job: JobFacts) -> Bool { fits(job, nextTo: busy, strict: true) }

    var openPrograms: Set<JobID> {
        Set(snapshot.jobs.filter { $0.phase == .onBreak(loaded: true) }.map(\.id)).subtracting(started)
    }

    // MARK: Kinds of job

    func seconds(_ job: JobFacts) -> Double? {
        if case .seconds(let value) = job.forecast { value } else { nil }
    }
    func isQuick(_ job: JobFacts) -> Bool {
        job.placement == .automatic && (seconds(job) ?? .infinity) <= limits.quickJob
    }
    func isVisitor(_ job: JobFacts) -> Bool {
        isQuick(job) || (job.placement == .automatic && job.forecast == .needsTrial)
    }
    func isPatienceSpent(_ job: JobFacts) -> Bool {
        job.frontSince.map { snapshot.now.timeIntervalSince($0) >= limits.frontPatience } ?? false
    }
    func isHand(_ job: JobFacts) -> Bool { if case .byHand = job.placement { true } else { false } }
    /// Seconds a quick job or a trial may take.
    func cost(_ job: JobFacts) -> Double { seconds(job) ?? limits.quickJob }

    /// A render on a break is still the current render. It may carry on before anything but Go first.
    func isCurrent(_ job: JobFacts) -> Bool { job.isOnBreak && job.placement != .background }

    /// Whether the rules put `a` ahead of `b`. `nil` if they don't say, or can be read both ways.
    func isAhead(_ a: JobFacts, _ b: JobFacts) -> Bool? {
        func rank(_ job: JobFacts) -> Int? {
            switch job.placement {
            case .byHand(.next): 0
            case .first: 1
            case .automatic: 2
            case .background: 3
            case .byHand: nil
            }
        }
        guard let x = rank(a), let y = rank(b) else { return nil }
        // Next in line waits for the current render, and Go first doesn't.
        if x + y == 1, snapshot.jobs.contains(where: { $0.phase != .waiting }) { return nil }
        if isCurrent(a) || isCurrent(b), x != y || isCurrent(a) != isCurrent(b),
            ![x, y].contains(where: [1, 3].contains)
        {
            return nil
        }
        if x != y { return x < y }
        return x == 2 ? a.waitingSince < b.waitingSince : nil
    }

    // MARK: Checks

    func faults() -> [Fault] {
        var faults: [Fault] = []
        func fail(_ rule: String, _ detail: String) { faults.append(Fault(rule: rule, detail: detail)) }
        checkShape(fail)
        guard faults.isEmpty else { return faults }
        checkStarts(fail)
        checkOrder(fail)
        checkBreaks(fail)
        checkCloses(fail)
        checkGuests(fail)
        for job in idle { checkReason(of: job, fail) }
        checkFront(fail)
        checkProgress(fail)
        return faults
    }

    private typealias Report = (String, String) -> Void

    /// Every job is accounted for once, and only real jobs are named.
    private func checkShape(_ fail: Report) {
        if started.count != decision.start.count { fail("shape", "starts a job twice: \(decision.start)") }
        for id in decision.start where byID[id]?.isRendering ?? true { fail("shape", "starts \(id)") }
        if Set(decision.waiting.keys) != Set(idle.map(\.id)) {
            fail(
                "one reason each",
                "reasons for \(decision.waiting.keys.sorted()), idle \(idle.map(\.id).sorted())")
        }
        for id in decision.trials where !started.contains(id) || byID[id]?.forecast != .needsTrial {
            fail("shape", "trial of \(id)")
        }
        for (guest, host) in decision.guests where !started.contains(guest) || byID[host]?.isOnBreak != true {
            fail("shape", "guest \(guest) of \(host)")
        }
        for (host, id) in decision.breaks
        where byID[host]?.isRendering != true || byID[id]?.isRendering ?? true {
            fail("shape", "break of \(host) for \(id)")
        }
        for (open, id) in decision.close
        where byID[open]?.phase != .onBreak(loaded: true) || started.contains(open)
            || byID[id]?.isRendering ?? true
        {
            fail("shape", "close \(open) for \(id)")
        }
        let line = Set(decision.line)
        let all = Set(snapshot.jobs.filter { !$0.isRendering }.map(\.id))
        if line.count != decision.line.count || !(line == all || line == all.subtracting(started)) {
            fail("line", "line \(decision.line), not rendering \(all.sorted())")
        }
        if let front = decision.front, byID[front] == nil || busy.contains(front) {
            fail("front", "front \(front) isn't waiting")
        }
    }

    private func checkStarts(_ fail: Report) {
        for id in decision.start {
            guard let job = byID[id] else { continue }
            if isBlocked(job) { fail("start blocked", "starts \(id)") }
            let others = busy.subtracting([id])
            if job.workload == .graphics {
                let count = busy.count { byID[$0]?.workload == .graphics } + snapshot.mac.outsideGraphicsJobs
                if count > limits.graphicsJobs { fail("graphics limit", "starts \(id), \(count) at once") }
            }
            if !others.isEmpty, job.memoryNeed == nil { fail("runs alone", "starts \(id) next to \(others)") }
            if others.contains(where: { byID[$0]?.memoryNeed == nil }) {
                fail("runs alone", "starts \(id) next to a job that is being measured")
            }
            if job.memoryNeed != nil, memoryLeft(running: busy, strict: false) < 0 {
                fail("memory", "starts \(id), over by \(-memoryLeft(running: busy, strict: false) >> 20) MB")
            }
        }
    }

    private func checkOrder(_ fail: Report) {
        // Held jobs are last, and the line follows the order in the rules.
        let line = decision.line.compactMap { byID[$0] }
        if let firstHeld = line.firstIndex(where: { $0.placement == .byHand(.hold) }),
            line[firstHeld...].contains(where: { $0.placement != .byHand(.hold) })
        {
            fail("line", "a job on hold isn't last")
        }
        for (index, job) in line.enumerated() where job.phase == .waiting && !isVisitor(job) {
            for later in line[(index + 1)...] where later.phase == .waiting && !isVisitor(later) {
                let wrong: Bool? =
                    switch snapshot.order {
                    case .automatic: isAhead(later, job)
                    case .asAdded, .byHand:
                        job.placement == .automatic && later.placement == .automatic
                            ? later.waitingSince < job.waitingSince : nil
                    }
                if wrong == true { fail("line order", "\(job.id) is ahead of \(later.id)") }
            }
        }
        for id in decision.start {
            guard let job = byID[id] else { continue }
            for other in idle where !isBlocked(other) {
                if snapshot.order != .automatic {
                    if let a = place[other.id], let b = place[id], a < b {
                        let isClosing =
                            decision.close.values.contains(other.id) || decision.close[other.id] != nil
                        fail(
                            isClosing ? "fixed order while a program closes" : "fixed order",
                            "\(id) passes \(other.id)")
                    }
                } else if decision.guests[id] == nil, isAhead(other, job) == true,
                    fits(other, nextTo: busy.subtracting([id]), strict: true)
                {
                    if case .roomKeptFor = decision.waiting[other.id] { continue }
                    // Closing it for a job that then has no room is a fault of its own.
                    if decision.close[other.id] != nil { continue }
                    let isPausedFirst = other.placement == .first && isCurrent(other) && isCurrent(job)
                    fail(
                        isPausedFirst ? "paused Go first isn't next" : "passes a job that fits",
                        "\(id) passes \(other.id)")
                }
            }
        }
    }

    private func checkBreaks(_ fail: Report) {
        if snapshot.order != .automatic, !decision.breaks.isEmpty {
            fail("fixed order", "asks for breaks \(decision.breaks)")
        }
        let stopping = asked.union(decision.breaks.keys)
        for (hostID, id) in decision.breaks {
            guard let host = byID[hostID], let job = byID[id] else { continue }
            if !host.canBreak { fail("break", "\(hostID) can't break") }
            if isBlocked(job) { fail("break", "of \(hostID) for \(id), which can't run anyway") }
            let givesWay = host.placement == .background && job.placement != .background
            if job.placement != .first, !givesWay {
                if !isVisitor(job) {
                    fail("break", "of \(hostID) for \(id), which has to wait its turn")
                } else {
                    if let left = seconds(host), left <= limits.quickJob {
                        fail("break of a job that is nearly done", "\(hostID) for \(id)")
                    }
                    let reload = decision.close[hostID] == nil ? 0 : host.loadingTime
                    if host.quickTimeGiven + cost(job) + reload > limits.quickShare {
                        fail("quick share", "break of \(hostID) for \(id) is over its share")
                    }
                    // The program has to close if the job has no room next to it.
                    let after = busy.subtracting(stopping)
                    if !fits(job, nextTo: after, strict: false),
                        host.quickTimeGiven + cost(job) + host.loadingTime > limits.quickShare,
                        openPrograms.isEmpty, stopping == [hostID]
                    {
                        fail("quick share", "break of \(hostID) for \(id) is over its share with loading")
                    }
                }
            }
            let gone = openPrograms.union(stopping)
            if !fits(job, nextTo: busy.subtracting(stopping), gone: gone, strict: false) {
                fail("break that doesn't help", "\(hostID) for \(id)")
            }
            if fits(job, nextTo: busy.subtracting(stopping.subtracting([hostID])), strict: true) {
                fail("break that isn't needed", "\(hostID) for \(id)")
            }
        }
    }

    private func checkCloses(_ fail: Report) {
        let stopping = asked.union(decision.breaks.keys)
        for (openID, id) in decision.close {
            guard let open = byID[openID], let job = byID[id] else { continue }
            if openID == id {
                fail("closes a job for itself", "\(id)")
                continue
            }
            if isBlocked(job) { fail("close", "\(openID) for \(id), which can't run anyway") }
            let gone = openPrograms.union(stopping)
            if !fits(job, nextTo: Set(rendering.map(\.id)).subtracting(stopping), gone: gone, strict: false) {
                fail("closes in vain, still no room", "\(openID) for \(id)")
            } else if !fits(job, nextTo: busy.subtracting(stopping), gone: gone, strict: false) {
                fail("closes in vain, another job takes the place", "\(openID) for \(id)")
            }
            let others = Set(decision.close.keys).subtracting([openID])
            if fits(job, nextTo: busy, gone: others, strict: true) {
                fail("close that isn't needed", "\(openID) for \(id)")
            }
            if snapshot.order == .automatic, isVisitor(job), open.placement != .background, !isBlocked(open),
                isAhead(open, job) == true,
                open.quickTimeGiven + cost(job) + open.loadingTime > limits.quickShare,
                fits(open, nextTo: busy, strict: true)
            {
                fail("quick share", "closes \(openID) for \(id), over its share")
            }
        }
    }

    private func checkGuests(_ fail: Report) {
        if snapshot.order != .automatic, !decision.guests.isEmpty {
            fail("fixed order", "lets guests in: \(decision.guests)")
        }
        for id in decision.start where decision.guests[id] == nil && snapshot.order == .automatic {
            guard let job = byID[id], job.phase == .waiting, isVisitor(job) else { continue }
            // Going in where a paused render could carry on takes that render's time, so it has to be counted.
            for host in idle
            where isCurrent(host) && host.placement == .automatic && !isBlocked(host)
                && fits(host, nextTo: busy.subtracting([id]), strict: true) && !fitsAfterwards(host)
            {
                fail("guest that isn't counted", "\(id) takes the place of \(host.id)")
            }
        }
        for (host, guests) in Dictionary(grouping: decision.guests.keys, by: { decision.guests[$0]! }) {
            guard let host = byID[host] else { continue }
            for id in guests {
                guard let job = byID[id] else { continue }
                if !isVisitor(job) { fail("guest", "\(id) isn't a quick job") }
                if job.forecast == .needsTrial, !decision.trials.contains(id) {
                    fail("guest", "\(id) goes in without a trial")
                }
            }
            // Guests side by side share the same seconds, so the longest one counts.
            let time = guests.compactMap { byID[$0].map(cost) }.max() ?? 0
            if host.quickTimeGiven + time > limits.quickShare {
                fail("quick share", "guests \(guests.sorted()) of \(host.id) are over its share")
            }
        }
    }

    /// The reason has to be true, and it has to be what keeps the job waiting.
    private func checkReason(of job: JobFacts, _ fail: Report) {
        guard let reason = decision.waiting[job.id] else { return }
        let id = job.id
        func expect(_ isTrue: Bool, _ why: String = "") {
            let kind = "\(reason)".prefix { $0 != "(" }
            if !isTrue { fail("untrue reason \(kind)", "\(id): \(reason) \(why)") }
        }
        let isAboutRoom: Bool
        switch reason {
        case .onHold:
            expect(job.placement == .byHand(.hold))
            isAboutRoom = false
        case .mac(let hold):
            expect(snapshot.mac.hold == hold)
            isAboutRoom = false
        case .setHours:
            expect(!job.isWithinSetHours)
            isAboutRoom = false
        case .jobs(let ids):
            expect(!ids.isEmpty && Set(ids) == unfinished(job) && ids.count == Set(ids).count)
            isAboutRoom = false
        case .disk(let free, let lowest):
            expect(job.freeDisk == free && lowest == limits.lowestDiskSpace && free < lowest)
            isAboutRoom = false
        case .tooBig(let needs, let most):
            expect(job.memoryNeed == needs && most == self.most && needs > most)
            isAboutRoom = false
        case .turn(let other):
            let isAhead =
                busy.contains(other)
                || (place[other].flatMap { a in place[id].map { a < $0 } } ?? false)
            expect(other != id && byID[other] != nil && isAhead, "not ahead")
            isAboutRoom = true
        case .outsideRender:
            expect(
                snapshot.mac.outsideGraphicsJobs > 0 && (job.workload == .graphics || job.memoryNeed == nil))
            let graphics = busy.count { byID[$0]?.workload == .graphics } + snapshot.mac.outsideGraphicsJobs
            expect(graphics >= limits.graphicsJobs || job.memoryNeed == nil, "there is room")
            isAboutRoom = true
        case .memory(let needs, let available):
            expect(needs > available, "enough is available")
            if needs <= 0 { fail("needs 0 GB", "\(id): \(reason)") }
            expect(needs == job.memoryNeed || job.memoryNeed == nil, "wrong need")
            if job.memoryNeed != nil {
                expect(memoryLeft(running: busy.union([id]), strict: true) < 0, "enough is available")
            }
            isAboutRoom = true
        case .mustRunAlone(let other):
            expect(job.memoryNeed == nil && other != id && busy.contains(other))
            isAboutRoom = true
        case .beingMeasured(let other):
            expect(other != id && busy.contains(other) && byID[other]?.memoryNeed == nil)
            isAboutRoom = true
        case .roomKeptFor(let other):
            expect(other != id && byID[other].map { !busy.contains(other) && !isBlocked($0) } ?? false)
            if let other = byID[other] {
                let isComing =
                    isPatienceSpent(other) || !asked.isEmpty || !decision.close.isEmpty
                    || !decision.breaks.isEmpty
                if !isComing {
                    fail(
                        "keeps room \(isHand(other) ? "at once for a job placed by hand" : "too early")",
                        "\(id): \(reason)")
                }
            }
            isAboutRoom = true
        case .nextBreak(let host):
            expect(asked.contains(host) || decision.breaks[host] != nil, "no break is coming")
            isAboutRoom = true
        case .closing(let open):
            expect(decision.close[open] != nil, "it isn't closing")
            isAboutRoom = true
        case .onBreak(let other):
            expect(job.isOnBreak && other != id && other.map { byID[$0] != nil } ?? true)
            isAboutRoom = true
        }
        if isAboutRoom, isBlocked(job) {
            let isTooBig = (job.memoryNeed ?? 0) > most
            fail(isTooBig ? "hides that a job is too big" : "hides what blocks it", "\(id): \(reason)")
        }

        // A job that fits starts, unless a rule holds it back.
        guard isAboutRoom, !isBlocked(job), snapshot.order == .automatic, fitsAfterwards(job) else { return }
        if case .roomKeptFor = reason { return }
        if decision.close[id] != nil { return }
        // Background waits as long as anything else might use the Mac.
        if job.placement == .background,
            snapshot.jobs.contains(where: { $0.placement != .background && !isBlocked($0) })
        {
            return
        }
        if case .nextBreak = reason {
            fail("break that isn't needed", "\(id) could start: \(reason)")
            return
        }
        fail("fits but waits", "\(id) (\(job.placement)): \(reason)")
    }

    /// Once the front job has waited long enough, nothing behind it takes its room.
    private func checkFront(_ fail: Report) {
        guard let id = decision.front, let front = byID[id] else { return }
        if isBlocked(front) { fail("front", "\(id) is blocked by something other than room") }
        guard snapshot.order == .automatic, isPatienceSpent(front) else { return }
        // Nobody knows when an outside render ends, so nothing has to stand still for it.
        if snapshot.mac.outsideGraphicsJobs > 0, front.workload == .graphics || front.memoryNeed == nil {
            return
        }
        // Other programs may be what keeps the front job from fitting, and waiting for those is no use.
        guard fits(front, nextTo: [], gone: Set(byID.keys), strict: false) else { return }
        let behind = started.filter { byID[$0].map { isAhead($0, front) == false } ?? false }
        guard !fits(front, nextTo: behind, gone: Set(byID.keys).subtracting(behind), strict: false) else {
            return
        }
        // A job that ends before the renders the front job waits for anyway costs it nothing.
        let wait = busy.subtracting(behind).compactMap { byID[$0].flatMap(seconds) }.max() ?? 0
        for id in behind {
            guard let job = byID[id], !isVisitor(job), (seconds(job) ?? .infinity) > wait else { continue }
            if front.placement == .first, job.canBreak { continue }
            fail(
                front.memoryNeed == nil ? "front patience, unmeasured job" : "front patience",
                "\(id) takes room that \(front.id) needs")
        }
    }

    /// With an idle Mac, something starts, or a program closes so that something can.
    private func checkProgress(_ fail: Report) {
        guard rendering.isEmpty, started.isEmpty, decision.close.isEmpty else { return }
        let ready = decision.line.compactMap { byID[$0] }.filter { !isBlocked($0) }
        // In a fixed order only the first job that can run has a claim.
        for job in snapshot.order == .automatic ? ready : Array(ready.prefix(1))
        where fits(job, nextTo: [], gone: openPrograms, strict: true) {
            let isHeldUp = openPrograms.contains { byID[$0].map(isBlocked) ?? false }
            fail(
                isHeldUp ? "memory held by a job that can't carry on" : "stuck",
                "nothing runs, though \(job.id) could: \(decision.waiting[job.id]!)")
        }
    }
}

// MARK: - Random snapshots

extension SeededRandom {
    fileprivate mutating func chance(_ percent: Int) -> Bool {
        Int.random(in: 0..<100, using: &self) < percent
    }
    fileprivate mutating func gigabytes(_ range: ClosedRange<Int>) -> Int64 {
        Int64(Int.random(in: range, using: &self)) << 30
    }
    fileprivate mutating func pick<T>(_ choices: [T]) -> T { choices.randomElement(using: &self)! }
}

private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func randomSnapshot(seed: UInt64) -> QueueSnapshot {
    var random = SeededRandom(seed: seed)
    var limits = Limits()
    limits.graphicsJobs = random.pick([1, 1, 2, 3])
    limits.memoryToKeepFree = random.pick([8, 8, 8, 0, 16]) << 30
    let count = Int.random(in: 1...9, using: &random)
    let ids = (1...30).shuffled(using: &random).prefix(count).map { JobID($0) }
    var ages = Array(1...600).shuffled(using: &random).map { Double($0) * 60 }
    let total: Int64 = random.pick([32, 64, 64, 128]) << 30

    var jobs = ids.map { id -> JobFacts in
        let phase: JobFacts.Phase =
            switch Int.random(in: 0..<100, using: &random) {
            case ..<62: .waiting
            case ..<74: .rendering(breakAsked: false)
            case ..<79: .rendering(breakAsked: true)
            case ..<92: .onBreak(loaded: true)
            default: .onBreak(loaded: false)
            }
        let placement: Placement =
            switch Int.random(in: 0..<100, using: &random) {
            case ..<50: .automatic
            case ..<62: .first
            case ..<74: .background
            case ..<84: .byHand(.next)
            case ..<94: .byHand(.after(random.chance(90) ? random.pick(ids) : JobID(99)))
            default: phase == .waiting ? .byHand(.hold) : .automatic
            }
        let since = start.addingTimeInterval(-ages.removeLast())
        var job = JobFacts(
            id: id, phase: phase, workload: random.chance(75) ? .graphics : .processor, placement: placement,
            placedAt: since.addingTimeInterval(Double.random(in: 0...30, using: &random)), waitingSince: since
        )
        job.memoryNeed = random.chance(80) ? random.gigabytes(1...(random.chance(15) ? 80 : 24)) : nil
        job.canBreak = random.chance(75)
        switch Int.random(in: 0..<100, using: &random) {
        case ..<35: job.forecast = .seconds(Double.random(in: 5...300, using: &random))
        case ..<75: job.forecast = .seconds(Double.random(in: 301...40_000, using: &random))
        case ..<90:
            job.forecast = .needsTrial
            job.canBreak = true
        default: job.forecast = .unknown
        }
        job.loadingTime = random.pick([0, 20, 120, 400])
        if phase != .waiting {
            job.quickTimeGiven = random.pick([0, 0, 200, 450, 600])
            if phase != .onBreak(loaded: false) {
                let need = job.memoryNeed ?? random.gigabytes(1...24)
                job.memoryUsed = random.chance(50) ? need : need / 3
            }
            if job.isOnBreak { job.canBreak = true }
        }
        job.freeDisk = random.pick([nil, 900, 900, 900, 900, 900, 900, 20] as [Int64?]).map {
            $0 * 1_000_000_000
        }
        job.isWithinSetHours = random.chance(93)
        return job
    }
    // Jobs that wait for others, in chains and now and then in a circle or for a job that is gone.
    for index in jobs.indices where random.chance(15) {
        let other = random.chance(10) ? JobID(98) : random.pick(ids)
        if other != jobs[index].id { jobs[index].waitsFor.insert(other) }
        if index > 0, random.chance(30) { jobs[index].waitsFor.insert(jobs[index - 1].id) }
    }
    let system = random.chance(12) ? total / 2 : random.gigabytes(3...8)
    var used: Int64 = 0
    for index in jobs.indices {
        // Programs can't hold more memory than there is.
        if used + jobs[index].memoryUsed + system > total {
            jobs[index].memoryUsed = 0
            if jobs[index].isOnBreak { jobs[index].phase = .onBreak(loaded: false) }
        }
        used += jobs[index].memoryUsed
    }
    return QueueSnapshot(
        now: start,
        mac: MacState(
            totalMemory: total, freeMemory: total - system - used,
            outsideGraphicsJobs: random.pick([0, 0, 0, 0, 0, 0, 1, 2]),
            hold: random.chance(4)
                ? random.pick([.queuePaused, .someoneIsUsingIt, .battery(percent: 9)]) : nil),
        limits: limits, order: random.pick([.automatic, .automatic, .automatic, .asAdded, .byHand]),
        jobs: jobs)
}

/// The same snapshot with everything that has no order put in another order.
private func shuffled(_ snapshot: QueueSnapshot, seed: UInt64) -> QueueSnapshot {
    var random = SeededRandom(seed: seed ^ 0xFFFF)
    var copy = snapshot
    copy.jobs.shuffle(using: &random)
    for index in copy.jobs.indices {
        var others = Set<JobID>(minimumCapacity: Int.random(in: 0...64, using: &random))
        for id in copy.jobs[index].waitsFor.sorted().reversed() { others.insert(id) }
        copy.jobs[index].waitsFor = others
    }
    return copy
}

/// What a snapshot looks like the moment its decision has been carried out.
private func carriedOut(_ decision: Scheduler.Decision, on snapshot: QueueSnapshot) -> QueueSnapshot {
    var copy = snapshot
    for index in copy.jobs.indices {
        let id = copy.jobs[index].id
        if decision.start.contains(id) { copy.jobs[index].phase = .rendering(breakAsked: false) }
        if decision.breaks[id] != nil { copy.jobs[index].phase = .rendering(breakAsked: true) }
    }
    return copy
}

private func describe(_ snapshot: QueueSnapshot) -> String {
    let jobs = snapshot.jobs.sorted { $0.id < $1.id }.map { job in
        let need = job.memoryNeed.map { "\($0 >> 30)" } ?? "?"
        return "  \(job.id) \(job.phase) \(job.workload) \(job.placement) \(job.forecast)"
            + " memory \(job.memoryUsed >> 30)/\(need) age \(Int(snapshot.now.timeIntervalSince(job.waitingSince)))"
            + " placed \(Int(snapshot.now.timeIntervalSince(job.placedAt)))"
            + " load \(Int(job.loadingTime)) given \(Int(job.quickTimeGiven)) \(job.canBreak ? "breaks" : "whole")"
            + (job.waitsFor.isEmpty ? "" : " waits for \(job.waitsFor.sorted())")
            + (job.frontSince.map { " front \(Int(snapshot.now.timeIntervalSince($0)))" } ?? "")
            + (job.isWithinSetHours ? "" : " off hours")
            + (job.freeDisk.map { " disk \($0 / 1_000_000_000)" } ?? "")
    }
    let mac = snapshot.mac
    return "\(snapshot.order), limit \(snapshot.limits.graphicsJobs), outside \(mac.outsideGraphicsJobs), "
        + "free \(mac.freeMemory >> 30) of \(mac.totalMemory >> 30), keep \(snapshot.limits.memoryToKeepFree >> 30)"
        + (mac.hold.map { ", \($0)" } ?? "") + "\n" + jobs.joined(separator: "\n")
}

/// Suspected faults of the scheduler. `SuspectedFaultTests` has the smallest example of each.
private let knownFaults: Set<String> = [
    "break that isn't needed",
    "by hand starts, then stops for Go first",
    "close that isn't needed",
    "closes a job for itself",
    "closes in vain, another job takes the place",
    "closes in vain, still no room",
    "fixed order while a program closes",
    "front patience, unmeasured job",
    "hides that a job is too big",
    "keeps room at once for a job placed by hand",
    "memory held by a job that can't carry on",
    "needs 0 GB",
    "paused Go first isn't next",
]

/// Everything one snapshot can show: the decision itself, asking again, and what comes right after.
private func faults(in snapshot: QueueSnapshot, seed: UInt64) -> [Fault] {
    let decision = Scheduler.decide(snapshot)
    var faults = RuleBook(snapshot, decision).faults()
    if Scheduler.decide(shuffled(snapshot, seed: seed)) != decision {
        faults.append(
            Fault(rule: "same answer", detail: "another order of the same jobs changes the decision"))
    }
    let after = carriedOut(decision, on: snapshot)
    let next = Scheduler.decide(after)
    let book = RuleBook(after, next)
    for id in decision.start {
        // An older long render goes first, and a quick job may go in at its first break.
        guard let other = next.breaks[id].flatMap({ book.byID[$0] }), !book.isVisitor(other) else { continue }
        let isHandThenFirst = other.placement == .first && book.byID[id].map(book.isHand) == true
        faults.append(
            Fault(
                rule: isHandThenFirst ? "by hand starts, then stops for Go first" : "starts and stops",
                detail: "\(id) for \(other.id)"))
    }
    return faults
}

/// The smallest snapshot that still shows a fault of this rule.
private func reduced(_ snapshot: QueueSnapshot, seed: UInt64, rule: String) -> QueueSnapshot {
    var best = snapshot
    func attempt(_ change: (inout QueueSnapshot) -> Void) {
        var copy = best
        change(&copy)
        if faults(in: copy, seed: seed).contains(where: { $0.rule == rule }) { best = copy }
    }
    for id in snapshot.jobs.map(\.id) {
        attempt { copy in
            let used = copy.jobs.first { $0.id == id }?.memoryUsed ?? 0
            copy.jobs.removeAll { $0.id == id }
            copy.mac.freeMemory += used
        }
    }
    attempt { $0.mac.outsideGraphicsJobs = 0 }
    attempt { $0.limits.graphicsJobs = 1 }
    attempt { $0.order = .automatic }
    attempt { $0.mac.freeMemory = $0.mac.totalMemory - (4 << 30) - $0.jobs.reduce(0) { $0 + $1.memoryUsed } }
    for index in best.jobs.indices {
        attempt { $0.jobs[index].waitsFor = [] }
        attempt { $0.jobs[index].placement = .automatic }
        attempt { $0.jobs[index].forecast = .seconds(7200) }
        attempt { $0.jobs[index].memoryNeed = max(1 << 30, $0.jobs[index].memoryUsed) }
        attempt { $0.jobs[index].quickTimeGiven = 0 }
        attempt { $0.jobs[index].loadingTime = 0 }
        attempt { $0.jobs[index].freeDisk = nil }
        attempt { $0.jobs[index].isWithinSetHours = true }
        attempt { $0.jobs[index].frontSince = nil }
        attempt { $0.jobs[index].workload = .graphics }
    }
    return best
}

/// Collects faults and explains the first few of each rule with a reduced snapshot.
private struct Findings {
    private var examples: [String: (count: Int, seeds: [(UInt64, QueueSnapshot)])] = [:]

    mutating func add(_ faults: [Fault], seed: UInt64, _ snapshot: QueueSnapshot) {
        for rule in Set(faults.map(\.rule)).subtracting(knownFaults) {
            examples[rule, default: (0, [])].count += 1
            if examples[rule]!.seeds.count < 3, examples[rule]!.seeds.last?.0 != seed {
                examples[rule]!.seeds.append((seed, snapshot))
            }
        }
    }

    func report(_ location: SourceLocation = #_sourceLocation) {
        for (rule, example) in examples.sorted(by: { $0.key < $1.key }) {
            let texts = example.seeds.map { seed, snapshot in
                let small = reduced(snapshot, seed: seed, rule: rule)
                let detail = faults(in: small, seed: seed).first { $0.rule == rule }?.detail ?? ""
                return "seed \(seed): \(detail)\n\(describe(small))\n  -> \(Scheduler.decide(small))"
            }
            Issue.record(
                "\(rule), \(example.count) times.\n\(texts.joined(separator: "\n"))", sourceLocation: location
            )
        }
    }
}

@Suite("Scheduler under stress")
struct SchedulerStressTests {
    @Test("Random snapshots never break a rule")
    func randomSnapshots() {
        var findings = Findings()
        for seed in UInt64(1)...40000 {
            var snapshot = randomSnapshot(seed: seed)
            findings.add(faults(in: snapshot, seed: seed), seed: seed, snapshot)
            // The service remembers since when a job is at the front. Let it have waited a while.
            let front = Scheduler.decide(snapshot).front
            guard let index = snapshot.jobs.firstIndex(where: { $0.id == front }) else { continue }
            snapshot.jobs[index].frontSince = snapshot.now.addingTimeInterval(seed % 2 == 0 ? -2400 : -600)
            findings.add(faults(in: snapshot, seed: seed), seed: seed, snapshot)
            if Scheduler.decide(snapshot).front != front {
                Issue.record("seed \(seed): \(front!) lost its place at the front\n\(describe(snapshot))")
            }
        }
        findings.report()
    }

    @Test("Automatic jobs never change the order of jobs placed by hand")
    func handOrderStands() {
        for seed in UInt64(1)...2000 {
            var snapshot = randomSnapshot(seed: seed)
            // Leave out jobs placed behind one that isn't placed by hand: they go where that one goes.
            var byHand = Set(snapshot.jobs.filter { $0.placement == .byHand(.next) }.map(\.id))
            for _ in snapshot.jobs {
                for job in snapshot.jobs {
                    if case .byHand(.after(let other)) = job.placement, byHand.contains(other) {
                        byHand.insert(job.id)
                    }
                }
            }
            let all = Scheduler.decide(snapshot).line.filter(byHand.contains)
            snapshot.jobs.removeAll { !byHand.contains($0.id) && !$0.isRendering }
            let alone = Scheduler.decide(snapshot).line.filter(byHand.contains)
            if Set(all) == Set(alone), all != alone {
                Issue.record("seed \(seed): \(all) with other jobs, \(alone) without\n\(describe(snapshot))")
            }
        }
    }
}

// MARK: - A simulated service

/// One job in the simulated service, with what is really true about it. The scheduler sees only `facts`.
private final class SimulatedJob {
    enum State: Equatable {
        case waiting
        case running(until: Double)
        case onBreak
        case closing(until: Double)
        case done
    }

    let id: JobID
    let added: Double
    var workload = Workload.graphics
    var placement = Placement.automatic
    var memory: Int64 = 4 << 30
    var frames = 1
    var frameTime = 60.0
    var loading = 0.0
    var canBreak = true
    var isMeasured = true
    var isForecastKnown = true
    var waitsFor: Set<JobID> = []

    var state = State.waiting
    var isLoaded = false
    var isLoading = false
    var isTrial = false
    var trialStart = 0.0
    var framesDone = 0
    var askedFor: JobID?
    var firstStart: Double?
    var end: Double?
    var frontSince: Double?
    /// The render this quick job went in for.
    var host: JobID?
    /// Whose sake it stands still for, and the stretches that quick jobs took.
    var stoppedFor: JobID?
    var given: [(from: Double, to: Double)] = []

    init(_ number: Int, added: Double) {
        id = JobID(number)
        self.added = added
    }

    var work: Double { loading + Double(frames) * frameTime }
    var isRunning: Bool { if case .running = state { true } else { false } }
    var used: Int64 { isLoaded ? (isLoading ? memory / 4 : memory) : 0 }

    func quickTime(at now: Double, window: Double) -> Double {
        given.reduce(0) { $0 + max(0, $1.to - max($1.from, now - window)) }
    }

    func facts(at now: Double, limits: Limits) -> JobFacts {
        let phase: JobFacts.Phase =
            switch state {
            case .running: .rendering(breakAsked: askedFor != nil)
            case .onBreak, .closing: .onBreak(loaded: isLoaded)
            case .waiting, .done: .waiting
            }
        let left = Double(frames - framesDone) * frameTime + (framesDone == 0 ? loading : 0)
        return JobFacts(
            id: id, phase: phase, workload: workload, placement: placement,
            placedAt: start.addingTimeInterval(added), waitingSince: start.addingTimeInterval(added),
            frontSince: frontSince.map(start.addingTimeInterval), memoryNeed: isMeasured ? memory : nil,
            memoryUsed: used,
            forecast: isForecastKnown ? .seconds(left) : (canBreak ? .needsTrial : .unknown),
            loadingTime: loading, canBreak: canBreak,
            quickTimeGiven: quickTime(at: now, window: limits.quickWindow), waitsFor: waitsFor)
    }
}

/// Carries out decisions the way the rules describe it, and watches what that does over time.
private struct SimulatedService {
    var limits = Limits()
    var total: Int64 = 64 << 30
    var system: Int64 = 6 << 30
    var jobs: [SimulatedJob]
    /// Rules that have a test of their own.
    var known: Set<String> = []

    private(set) var now = 0.0
    private(set) var problems: [String] = []
    private(set) var longestShare = 0.0
    private(set) var breaks = 0

    init(jobs: [SimulatedJob]) { self.jobs = jobs }

    private mutating func report(_ problem: String) {
        if problems.count < 5 { problems.append("at \(Int(now)) s: \(problem)") }
    }

    private func job(_ id: JobID) -> SimulatedJob? { jobs.first { $0.id == id } }
    private var present: [SimulatedJob] { jobs.filter { $0.added <= now && $0.state != .done } }

    mutating func run(until horizon: Double) {
        while now < horizon {
            for _ in 0..<6 where !decide() { break }
            var next = min(now + 60, horizon)
            for job in jobs where job.state != .done {
                if job.added > now { next = min(next, job.added) }
                switch job.state {
                case .running(let until), .closing(let until): next = min(next, until)
                default: break
                }
            }
            countQuickTime(until: next)
            now = next
            for job in present { advance(job) }
        }
    }

    private func isVisitor(_ job: SimulatedJob) -> Bool {
        job.placement == .automatic && (!job.isForecastKnown || job.work <= limits.quickJob)
    }

    /// Adds the coming stretch to every render that stands still for a quick job.
    private mutating func countQuickTime(until next: Double) {
        for host in present where host.state != .waiting && !host.isRunning {
            let guests = present.contains { $0.isRunning && $0.host == host.id }
            let coming = host.stoppedFor.flatMap(job).map { $0.state == .waiting && isVisitor($0) } ?? false
            guard guests || coming else { continue }
            host.given.append((now, next))
            longestShare = max(longestShare, host.quickTime(at: next, window: limits.quickWindow))
        }
    }

    private mutating func advance(_ job: SimulatedJob) {
        switch job.state {
        case .closing(let until) where until <= now:
            job.isLoaded = false
            job.state = .onBreak
        case .running(let until) where until <= now:
            if job.isLoading {
                job.isLoading = false
                job.state = .running(until: now + job.frameTime)
                return
            }
            job.framesDone += 1
            job.isMeasured = true
            if job.framesDone == job.frames {
                finish(job, as: .done)
                job.end = now
            } else if job.isTrial {
                finish(job, as: .waiting)
            } else if let other = job.askedFor {
                job.isForecastKnown = true
                job.state = .onBreak
                job.askedFor = nil
                job.stoppedFor = other
            } else {
                job.isForecastKnown = true
                job.state = .running(until: now + job.frameTime)
            }
        case .running where job.isTrial && now - job.trialStart >= limits.quickJob:
            // The frame took too long. It is lost, and the job is known to be a long one.
            finish(job, as: .waiting)
        default: break
        }
    }

    private func finish(_ job: SimulatedJob, as state: SimulatedJob.State) {
        job.state = state
        job.isLoaded = false
        job.isLoading = false
        job.isTrial = false
        job.isForecastKnown = true
        job.askedFor = nil
        job.host = nil
    }

    /// Asks the scheduler once. Returns whether anything started.
    private mutating func decide() -> Bool {
        let free = total - system - jobs.reduce(0) { $0 + $1.used }
        let snapshot = QueueSnapshot(
            now: start.addingTimeInterval(now), mac: MacState(totalMemory: total, freeMemory: free),
            limits: limits,
            jobs: present.map { $0.facts(at: now, limits: limits) })
        let decision = Scheduler.decide(snapshot)
        for fault in RuleBook(snapshot, decision).faults() where !known.contains(fault.rule) {
            report("\(fault)\n\(describe(snapshot))\n  -> \(decision)")
        }
        for job in present { job.frontSince = decision.front == job.id ? (job.frontSince ?? now) : nil }
        for (id, other) in decision.close {
            guard let job = job(id), job.state == .onBreak else { continue }
            job.state = .closing(until: now + 5)
            // Loading the scene again is part of what the quick job costs, so it counts from now on.
            if let other = self.job(other), isVisitor(other) { job.given.append((now - job.loading, now)) }
        }
        for (id, other) in decision.breaks {
            guard let job = job(id), job.askedFor == nil else { continue }
            job.askedFor = other
            breaks += 1
        }
        var hasStarted = false
        for id in decision.start {
            guard let job = job(id), job.state == .waiting || job.state == .onBreak else { continue }
            hasStarted = true
            begin(job, isTrial: decision.trials.contains(id), host: decision.guests[id])
        }
        let running = present.filter(\.isRunning)
        if running.count(where: { $0.workload == .graphics }) > limits.graphicsJobs {
            report("too many graphics jobs")
        }
        if running.count > 1, running.contains(where: { !$0.isMeasured }) {
            report("an unmeasured job has company")
        }
        if running.allSatisfy(\.isMeasured), free < limits.memoryToKeepFree {
            report("only \(free >> 20) MB free")
        }
        return hasStarted
    }

    private mutating func begin(_ job: SimulatedJob, isTrial: Bool, host: JobID?) {
        if !isTrial, job.firstStart == nil { job.firstStart = now }
        job.isTrial = isTrial
        job.trialStart = now
        job.host = host
        job.stoppedFor = nil
        if !job.isLoaded {
            job.isLoaded = true
            job.isLoading = true
        }
        job.state = .running(until: now + (job.isLoading ? job.loading : job.frameTime))
    }
}

/// Adds a job every `gap` seconds, give or take.
private func arrivals(
    every gap: Double, until end: Double, from number: Int, using random: inout SeededRandom,
    _ setUp: (SimulatedJob, inout SeededRandom) -> Void
) -> [SimulatedJob] {
    var jobs: [SimulatedJob] = []
    var time = Double.random(in: 0...gap, using: &random)
    while time < end {
        let job = SimulatedJob(number + jobs.count, added: time)
        setUp(job, &random)
        jobs.append(job)
        time += Double.random(in: 0.5...1.5, using: &random) * gap
    }
    return jobs
}

private let hour = 3600.0

@Suite("Scheduler over time")
struct SchedulerOverTimeTests {
    @Test("Every Automatic job starts, though new ones keep coming", arguments: UInt64(1)...8)
    func nobodyStarves(seed: UInt64) {
        var random = SeededRandom(seed: seed)
        let end = 30 * hour
        // Together more work than the Mac can do, so the line never empties.
        let long = arrivals(every: 1.2 * hour, until: end, from: 1, using: &random) { job, random in
            job.frames = Int.random(in: 20...60, using: &random)
            job.frameTime = Double.random(in: 40...150, using: &random)
            job.loading = random.pick([10, 60, 150])
            job.memory = random.gigabytes(4...40)
            job.canBreak = random.chance(80)
            job.isMeasured = random.chance(75)
            job.isForecastKnown = random.chance(60)
        }
        let quick = arrivals(every: 900, until: end, from: 1000, using: &random) { job, random in
            job.frameTime = Double.random(in: 20...200, using: &random)
            job.loading = 15
            job.memory = random.gigabytes(1...20)
            job.workload = random.chance(70) ? .graphics : .processor
        }
        let processor = arrivals(every: 2 * hour, until: end, from: 2000, using: &random) { job, random in
            job.workload = .processor
            job.frames = Int.random(in: 10...50, using: &random)
            job.memory = random.gigabytes(1...16)
        }
        var service = SimulatedService(jobs: long + quick + processor)
        service.limits.graphicsJobs = seed % 3 == 0 ? 2 : 1
        service.known = knownFaults
        service.run(until: end)
        #expect(service.problems.isEmpty, "seed \(seed)\n\(service.problems.joined(separator: "\n"))")

        let longest = service.jobs.map(\.work).max()!
        var worst = 0.0
        for job in service.jobs {
            // What was ahead when it came, slowed down by quick jobs, plus one render that had already gone
            // around it, and twice the patience.
            let ahead = service.jobs.filter { $0.added < job.added && ($0.end ?? .infinity) > job.added }
            let bound =
                1.5 * ahead.reduce(0) { $0 + $1.work } + 2 * longest + 2 * service.limits.frontPatience
            let wait = (job.firstStart ?? end) - job.added
            worst = max(worst, wait / bound)
            #expect(
                wait <= bound,
                "seed \(seed): job \(job.id) waited \(Int(wait)) s, at most \(Int(bound)) s is fair")
        }
        print(
            "SIM starve", seed, worst, service.longestShare, service.breaks,
            service.jobs.count { $0.end != nil }, service.jobs.count)
    }

    @Test("A job that needs the whole Mac gets it", arguments: [true, false], UInt64(1)...3)
    func bigJobGetsItsRoom(isMeasured: Bool, seed: UInt64) throws {
        var random = SeededRandom(seed: seed)
        // Two or three of these always run, and each fits beside the others.
        let small = arrivals(every: 500, until: 12 * hour, from: 1, using: &random) { job, random in
            job.frames = 20
            job.frameTime = Double.random(in: 45...75, using: &random)
            job.workload = random.chance(50) ? .graphics : .processor
            job.canBreak = random.chance(50)
        }
        let big = SimulatedJob(999, added: 2 * hour)
        big.memory = 45 << 30
        big.isMeasured = isMeasured
        big.frames = 30
        var service = SimulatedService(jobs: small + [big])
        service.limits.graphicsJobs = 3
        service.known = knownFaults
        service.run(until: 12 * hour)
        #expect(service.problems.isEmpty, "seed \(seed)\n\(service.problems.joined(separator: "\n"))")
        // Its patience, then the longest of the others, then what a render may lose to quick jobs.
        let bound = service.limits.frontPatience + small.map(\.work).max()! + service.limits.quickShare
        let wait = (big.firstStart ?? .infinity) - big.added
        #expect(wait <= bound + 60, "seed \(seed): it waited \(wait) s, at most \(bound) s is fair")
        print("SIM big", isMeasured, seed, wait, bound)
    }

    enum Visitors: CaseIterable { case fitBeside, needTheMemory, needTrials }

    @Test("Quick jobs get in, and keep to their share", arguments: Visitors.allCases, UInt64(1)...3)
    func quickJobsKeepToTheirShare(visitors: Visitors, seed: UInt64) throws {
        var random = SeededRandom(seed: seed)
        let long = SimulatedJob(1, added: 0)
        long.frames = 600
        long.frameTime = 70
        long.loading = 90
        long.memory = 40 << 30
        // Far more quick work than the share allows.
        let quick = arrivals(every: 200, until: 10 * hour, from: 10, using: &random) { job, random in
            job.frameTime = Double.random(in: 60...250, using: &random)
            job.loading = 10
            job.memory = visitors == .needTheMemory ? 20 << 30 : 4 << 30
            if visitors == .needTrials {
                job.frames = 40
                job.isForecastKnown = false
            }
        }
        var service = SimulatedService(jobs: [long] + quick)
        service.known = knownFaults
        service.run(until: 10 * hour)
        #expect(service.problems.isEmpty, "seed \(seed)\n\(service.problems.joined(separator: "\n"))")
        // A break can last a few seconds longer than planned, while a program closes.
        #expect(
            service.longestShare <= service.limits.quickShare + 30, "seed \(seed): \(service.longestShare) s")
        let visits =
            visitors == .needTrials ? quick.count { $0.isForecastKnown } : quick.count { $0.end != nil }
        #expect(visits >= 10, "seed \(seed): only \(visits) quick jobs got in over ten hours")
        #expect(long.framesDone > 380, "seed \(seed): the long render drew only \(long.framesDone) frames")
        print("SIM share", visitors, seed, service.longestShare, visits, long.framesDone)
    }

    @Test("A busy day with every placement", arguments: UInt64(1)...6)
    func everyPlacement(seed: UInt64) {
        var random = SeededRandom(seed: seed)
        let end = 24 * hour
        let jobs = arrivals(every: 1500, until: end, from: 1, using: &random) { job, random in
            job.placement = random.pick([
                .automatic, .automatic, .first, .background, .byHand(.next),
                .byHand(.after(JobID(max(1, job.id.number - 1)))),
            ])
            job.workload = random.chance(75) ? .graphics : .processor
            job.frames = random.pick([1, 3, 30, 60])
            job.frameTime = Double.random(in: 20...120, using: &random)
            job.loading = random.pick([5, 60, 200])
            job.memory = random.gigabytes(1...45)
            job.canBreak = random.chance(75)
            job.isMeasured = random.chance(80)
            job.isForecastKnown = random.chance(70)
            if random.chance(15), job.id.number > 2 { job.waitsFor = [JobID(job.id.number - 2)] }
        }
        var service = SimulatedService(jobs: jobs)
        service.limits.graphicsJobs = 1 + Int(seed % 3)
        service.known = knownFaults
        service.run(until: 2 * end)
        #expect(service.problems.isEmpty, "seed \(seed)\n\(service.problems.joined(separator: "\n"))")
        // Nothing new comes on the second day, so everything gets done, Background too.
        let left = service.jobs.filter { $0.end == nil }.map(\.id)
        #expect(left.isEmpty, "seed \(seed): \(left) never finished")
        #expect(
            service.longestShare <= service.limits.quickShare + 30, "seed \(seed): \(service.longestShare) s")
        print("SIM day", seed, service.longestShare, service.breaks, left)
    }
}
