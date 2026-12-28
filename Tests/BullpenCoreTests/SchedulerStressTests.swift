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
    let rendering: [JobFacts]
    let idle: [JobFacts]
    /// What renders once the decision is carried out.
    let busy: Set<JobID>
    let openPrograms: Set<JobID>

    init(_ snapshot: QueueSnapshot, _ decision: Scheduler.Decision) {
        self.snapshot = snapshot
        self.decision = decision
        byID = Dictionary(uniqueKeysWithValues: snapshot.jobs.map { ($0.id, $0) })
        let started = Set(decision.start)
        self.started = started
        rendering = snapshot.jobs.filter(\.isRendering)
        idle = snapshot.jobs.filter { !$0.isRendering && !started.contains($0.id) }
        busy = started.union(rendering.map(\.id))
        openPrograms = Set(snapshot.jobs.filter { $0.phase == .onBreak(loaded: true) }.map(\.id)).subtracting(
            started)
        place = Dictionary(
            decision.line.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var limits: Limits { snapshot.limits }
    var most: Int64 { snapshot.mac.totalMemory - limits.memoryToKeepFree }
    /// Renders that stop after their frame. The decision names all of them, also those that were asked before.
    var stopping: Set<JobID> { Set(decision.breaks.keys) }

    // MARK: Fitting

    func unfinished(_ job: JobFacts) -> Set<JobID> { job.waitsFor.filter { byID[$0] != nil } }

    /// Whether something other than room keeps the job from running.
    func isBlocked(_ job: JobFacts) -> Bool {
        job.placement == .byHand(.hold) || snapshot.mac.hold != nil || !job.isWithinSetHours
            || !unfinished(job).isEmpty || (job.freeDisk ?? .max) < limits.lowestDiskSpace
            || (job.memoryNeed ?? 0) > most
    }

    /// Whether it was placed right behind a job that isn't rendering yet. Jobs placed behind each other don't count.
    func isBehindAnother(_ job: JobFacts) -> Bool {
        guard case .byHand(.after(let other)) = job.placement, job.phase == .waiting, other != job.id,
            let next = byID[other], !next.isRendering, !started.contains(other)
        else { return false }
        // Follow the chain. If it comes back to this job, nobody is first and any of them may start.
        var current = next
        for _ in snapshot.jobs {
            guard case .byHand(.after(let further)) = current.placement, let step = byID[further] else {
                return true
            }
            if further == job.id { return false }
            current = step
        }
        return true
    }

    /// Whether it may not start now, however much room there is.
    func hasToWait(_ job: JobFacts) -> Bool { isBlocked(job) || isBehindAnother(job) }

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
            // Nobody knows what it will take, so programs open on a break have to close first.
            if snapshot.jobs.contains(where: {
                $0.id != job.id && $0.phase == .onBreak(loaded: true) && !gone.contains($0.id)
            }) {
                return false
            }
            // The rules don't say how much has to be free. Don't insist on a start when it's little.
            return !strict || memoryLeft(running: [], gone: gone, strict: true) > 0
        }
        // Carrying on with a program that already holds all it needs takes nothing new.
        if job.phase == .onBreak(loaded: true), growth(job) == 0 { return true }
        return memoryLeft(running: others.union([job.id]), gone: gone, strict: strict) >= 0
    }

    func fitsAfterwards(_ job: JobFacts) -> Bool { fits(job, nextTo: busy, strict: true) }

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
    /// Whether some job without room has a claim on whatever comes free.
    var isRoomKept: Bool {
        idle.contains { job in
            !hasToWait(job) && !fitsAfterwards(job)
                && (job.placement == .first || isHand(job) || isCurrent(job) || isPatienceSpent(job))
        }
    }
    /// Whether a break or a closing program makes room for this job right now.
    func isExpected(_ id: JobID) -> Bool {
        decision.breaks.values.contains(id) || decision.close.values.contains(id)
    }
    /// Seconds a quick job or a trial may take.
    func cost(_ job: JobFacts) -> Double { seconds(job) ?? limits.quickJob }

    /// A render on a break is still the current render. It may carry on before anything but Go first.
    func isCurrent(_ job: JobFacts) -> Bool { job.isOnBreak && job.placement != .background }

    /// Whether the rules put `a` ahead of `b`. `nil` if they don't say, or can be read both ways.
    func isAhead(_ a: JobFacts, _ b: JobFacts) -> Bool? {
        func rank(_ job: JobFacts) -> Int? {
            switch job.placement {
            case .first: 0
            case .byHand(.next): 1
            case .automatic: 2
            case .background: 3
            case .byHand: nil
            }
        }
        guard let x = rank(a), let y = rank(b) else { return nil }
        if isCurrent(a) || isCurrent(b), x != y || isCurrent(a) != isCurrent(b),
            ![x, y].contains(where: [0, 3].contains)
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
        checkPlacesBehind(fail)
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
            if isBehindAnother(job) { fail("starts before the job it is behind", "\(id) \(job.placement)") }
            if job.memoryNeed == nil, !openPrograms.isEmpty {
                fail("unmeasured next to open programs", "\(id)")
            }
            if growth(job) > 0, memoryLeft(running: busy, strict: false) < 0 {
                fail("memory", "starts \(id), over by \(-memoryLeft(running: busy, strict: false) >> 20) MB")
            }
        }
    }

    private func checkOrder(_ fail: Report) {
        // Held jobs are last, and the line follows the order in the rules.
        let line = decision.line.compactMap { byID[$0] }
        if let firstHeld = line.firstIndex(where: { $0.placement == .byHand(.hold) }),
            line[firstHeld...].contains(where: { $0.placement != .byHand(.hold) && !isBehindAnother($0) })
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
            for other in idle where !hasToWait(other) {
                if snapshot.order != .automatic {
                    if let a = place[other.id], let b = place[id], a < b,
                        !isHand(other) || fits(other, nextTo: busy.subtracting([id]), strict: true)
                    {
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
                    if case .nextBreak = decision.waiting[other.id], isRoomKept { continue }
                    let isPausedFirst = other.placement == .first && isCurrent(other) && isCurrent(job)
                    let isQuickPassing = isVisitor(job) && snapshot.jobs.contains(where: isCurrent)
                    fail(
                        isPausedFirst
                            ? "paused Go first isn't next"
                            : isQuickPassing
                                ? "quick job passes an older one, uncounted" : "passes a job that fits",
                        "\(id) passes \(other.id)")
                }
            }
        }
    }

    /// A job right behind one that starts now comes next, so a later one mustn't take its place in the meantime.
    private func checkPlacesBehind(_ fail: Report) {
        for job in idle where !isBlocked(job) && !fitsAfterwards(job) {
            guard case .byHand(.after(let other)) = job.placement, started.contains(other) else { continue }
            for id in started where id != other && byID[id]?.phase == .waiting {
                guard let taker = byID[id], !isHand(taker), taker.placement != .first, !isVisitor(taker),
                    (place[other] ?? 0) < (place[id] ?? 0),
                    fits(job, nextTo: busy.subtracting([id]), strict: true)
                else { continue }
                fail("takes the place of a job placed behind", "\(id) takes the place of \(job.id)")
            }
        }
    }

    private func checkBreaks(_ fail: Report) {
        if snapshot.order != .automatic, !decision.breaks.isEmpty {
            fail("fixed order", "asks for breaks \(decision.breaks)")
        }
        if Set(decision.breaks.values).count > 1 { fail("one break at a time", "\(decision.breaks)") }
        for (hostID, id) in decision.breaks {
            guard let host = byID[hostID], let job = byID[id] else { continue }
            if host.guestOf != nil { fail("break", "\(hostID) is a guest") }
            if !host.canBreak { fail("break", "\(hostID) can't break") }
            if hasToWait(job) { fail("break", "of \(hostID) for \(id), which can't run anyway") }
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
                        fail("quick share with loading", "break of \(hostID) for \(id) is over its share")
                    }
                }
            }
            let gone = openPrograms.union(stopping)
            if !fits(job, nextTo: busy.subtracting(stopping), gone: gone, strict: false) {
                fail("break that doesn't help", "\(hostID) for \(id)")
            }
            // While room is kept for another job, a quick one may still take its share from a long render.
            if !(isVisitor(job) && isRoomKept),
                fits(job, nextTo: busy.subtracting(stopping.subtracting([hostID])), strict: true)
            {
                fail("break that isn't needed", "\(hostID) for \(id)")
            }
        }
    }

    private func checkCloses(_ fail: Report) {
        for (openID, id) in decision.close {
            guard let open = byID[openID], let job = byID[id] else { continue }
            if openID == id {
                fail("closes a job for itself", "\(id)")
                continue
            }
            if hasToWait(job) { fail("close", "\(openID) for \(id), which can't run anyway") }
            let gone = openPrograms.union(stopping)
            if !fits(job, nextTo: Set(rendering.map(\.id)).subtracting(stopping), gone: gone, strict: false) {
                fail("closes in vain, still no room", "\(openID) for \(id)")
            } else if !fits(job, nextTo: busy.subtracting(stopping), gone: gone, strict: false) {
                fail("closes in vain, another job takes the place", "\(openID) for \(id)")
            }
            let others = Set(decision.close.filter { $0.value == id }.keys).subtracting([openID])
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
            where isCurrent(host) && host.placement == .automatic && host.waitingSince < job.waitingSince
                && !isBlocked(host)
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
            // The host still has to load again if its program has closed.
            let reload = host.phase == .onBreak(loaded: false) ? host.loadingTime : 0
            if host.quickTimeGiven + time > limits.quickShare {
                fail("quick share", "guests \(guests.sorted()) of \(host.id) are over its share")
            } else if host.quickTimeGiven + time + reload > limits.quickShare {
                fail("quick share with loading", "guests \(guests.sorted()) of \(host.id) are over its share")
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
                // With a break on its way, a job may also wait for one that fits in better then.
                busy.contains(other) || !decision.breaks.isEmpty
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
            expect(needs == job.memoryNeed || needs == job.stillToTake, "wrong need")
            if job.memoryNeed != nil {
                expect(
                    memoryLeft(running: busy.union([id]).union(decision.breaks.values), strict: true) < 0,
                    "enough is available")
            }
            isAboutRoom = true
        case .lowMemory(let free, let keep):
            expect(free <= snapshot.mac.freeMemory && keep == limits.memoryToKeepFree && free < keep)
            isAboutRoom = true
        case .mustRunAlone(let other):
            expect(
                job.memoryNeed == nil && other != id
                    && (busy.contains(other) || openPrograms.contains(other) || isExpected(other)))
            isAboutRoom = true
        case .beingMeasured(let other):
            expect(
                other != id && (busy.contains(other) || isExpected(other)) && byID[other]?.memoryNeed == nil)
            isAboutRoom = true
        case .roomKeptFor(let otherID):
            // A render that stops for a quick job gets its room back too.
            let canUseIt = byID[otherID].map { !busy.contains(otherID) && !hasToWait($0) } ?? false
            expect(otherID != id && (canUseIt || stopping.contains(otherID)))
            // Go first and jobs placed by hand get their room at once, the others when their patience is over.
            if let other = byID[otherID], other.placement != .first, !isHand(other), !other.isOnBreak,
                !stopping.contains(otherID)
            {
                expect(
                    isPatienceSpent(other) || !decision.close.isEmpty || !decision.breaks.isEmpty,
                    "it isn't entitled to the room yet")
            }
            isAboutRoom = true
        case .nextBreak(let host):
            expect(decision.breaks[host] != nil, "no break is coming")
            isAboutRoom = true
        case .closing(let open):
            expect(decision.close[open] != nil, "it isn't closing")
            isAboutRoom = true
        case .onBreak(let other):
            expect(job.isOnBreak && other != id && byID[other] != nil)
            isAboutRoom = true
        }
        if isAboutRoom, isBlocked(job) {
            let isTooBig = (job.memoryNeed ?? 0) > most
            fail(isTooBig ? "hides that a job is too big" : "hides what blocks it", "\(id): \(reason)")
        }

        // A job that fits starts, unless a rule holds it back.
        guard isAboutRoom, !hasToWait(job), snapshot.order == .automatic, fitsAfterwards(job) else { return }
        if case .roomKeptFor = reason { return }
        if decision.close[id] != nil { return }
        // Background waits as long as anything else might use the Mac.
        if job.placement == .background,
            snapshot.jobs.contains(where: { $0.placement != .background && !isBlocked($0) })
        {
            return
        }
        if case .nextBreak = reason {
            if isVisitor(job), isRoomKept { return }
            fail("break that isn't needed", "\(id) could start: \(reason)")
            return
        }
        if isRoomKept || !decision.breaks.isEmpty || !decision.close.isEmpty { return }
        fail("fits but waits", "\(id) (\(job.placement)): \(reason)")
    }

    /// Once the front job has waited long enough, nothing behind it takes its room.
    private func checkFront(_ fail: Report) {
        for job in idle where job.placement == .first || job.placement == .byHand(.next) {
            checkRoom(for: job, fail)
        }
        guard let id = decision.front, let front = byID[id] else { return }
        if hasToWait(front) { fail("front", "\(id) is blocked by something other than room") }
        if front.placement == .first || front.placement == .byHand(.next) {
            fail("front", "\(id) was placed there, so it needs no patience")
        }
        if isPatienceSpent(front) { checkRoom(for: front, fail) }
    }

    /// Nothing behind `front` takes the room it needs, except quick jobs.
    private func checkRoom(for front: JobFacts, _ fail: Report) {
        guard snapshot.order == .automatic, !hasToWait(front) else { return }
        // Nobody knows when an outside render ends, so nothing has to stand still for it.
        if snapshot.mac.outsideGraphicsJobs > 0, front.workload == .graphics || front.memoryNeed == nil {
            return
        }
        // Other programs may be what keeps the front job from fitting, and waiting for those is no use.
        guard fits(front, nextTo: [], gone: Set(byID.keys), strict: false) else { return }
        let behind = started.filter { byID[$0].map { isAhead($0, front) == false } ?? false }
        // A job that ends before the renders the front job waits for anyway costs it nothing.
        let wait = busy.subtracting(behind).compactMap { byID[$0].flatMap(seconds) }.max() ?? 0
        for id in behind {
            guard let job = byID[id], !isVisitor(job), (seconds(job) ?? .infinity) > wait else { continue }
            if front.placement == .first, job.canBreak { continue }
            // Carrying on in a program that is still open takes nothing new.
            if job.phase == .onBreak(loaded: true), growth(job) == 0 { continue }
            if fits(front, nextTo: [id], gone: Set(byID.keys).subtracting([id]), strict: false) { continue }
            fail(
                decision.close.isEmpty ? "room kept" : "room kept while a program closes",
                "\(id) takes room that \(front.id) needs")
        }
    }

    /// With an idle Mac, something starts, or a program closes so that something can.
    private func checkProgress(_ fail: Report) {
        guard rendering.isEmpty, started.isEmpty, decision.close.isEmpty,
            snapshot.mac.outsideGraphicsJobs == 0
        else { return }
        let ready = decision.line.compactMap { byID[$0] }.filter { !hasToWait($0) }
        // In a fixed order only the first job that can run has a claim.
        for job in snapshot.order == .automatic ? ready : Array(ready.prefix(1))
        where fits(job, nextTo: [], gone: openPrograms, strict: true) {
            let isHeldUp = !openPrograms.isEmpty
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

/// `BULLPEN_NIGHTS` asks for a longer run here too.
private let nights = UInt64(ProcessInfo.processInfo.environment["BULLPEN_NIGHTS"] ?? "") ?? 0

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
            case ..<79: .rendering(breakFor: nil)
            case ..<92: .onBreak(loaded: true)
            default: .onBreak(loaded: false)
            }
        let placement: Placement =
            switch Int.random(in: 0..<100, using: &random) {
            case ..<50: .automatic
            case ..<62: .first
            case ..<74: .background
            case ..<84: .byHand(.next)
            case ..<94: .byHand(.after(ids.filter { $0 != id }.randomElement(using: &random) ?? JobID(99)))
            default: .byHand(.hold)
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
        // A render only stops between frames, and by then it has been measured.
        if job.isOnBreak, job.memoryNeed == nil { job.memoryNeed = random.gigabytes(1...24) }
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
    // Quick jobs that are in as guests.
    for index in jobs.indices where jobs[index].isRendering && jobs[index].placement == .automatic {
        guard case .seconds(...300) = jobs[index].forecast, let host = jobs.first(where: \.isOnBreak) else {
            continue
        }
        jobs[index].guestOf = host.id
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

/// What a snapshot looks like the moment its decision has been carried out. If `later`, the renders that were
/// asked to stop have done so, and programs have closed.
private func carriedOut(_ decision: Scheduler.Decision, on snapshot: QueueSnapshot, later: Bool)
    -> QueueSnapshot
{
    var copy = snapshot
    for index in copy.jobs.indices {
        let id = copy.jobs[index].id
        if decision.start.contains(id) {
            copy.jobs[index].phase = .rendering(breakFor: nil)
            copy.jobs[index].guestOf = decision.guests[id]
        }
        if copy.jobs[index].isRendering {
            copy.jobs[index].phase = .rendering(breakFor: decision.breaks[id])
            if later, decision.breaks[id] != nil { copy.jobs[index].phase = .onBreak(loaded: true) }
        }
        if later, decision.close[id] != nil {
            copy.mac.freeMemory += copy.jobs[index].memoryUsed
            copy.jobs[index].memoryUsed = 0
            copy.jobs[index].phase = .onBreak(loaded: false)
        }
        copy.jobs[index].frontSince = decision.front == id ? (copy.jobs[index].frontSince ?? copy.now) : nil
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
            + (job.guestOf.map { " guest of \($0)" } ?? "")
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

/// Rules that may very rarely not hold. See the known limit in docs/decisions/0004.
///
/// With several programs open on breaks at once, one may close for a job and a quick job may then go in first. No
/// frame is lost, and the program loads once more than needed.
private let knownFaults: Set<String> = ["close that isn't used"]

/// Everything one snapshot can show: the decision itself, asking again, and what comes right after.
private func faults(in snapshot: QueueSnapshot, seed: UInt64) -> [Fault] {
    let decision = Scheduler.decide(snapshot)
    var faults = RuleBook(snapshot, decision).faults()
    if Scheduler.decide(shuffled(snapshot, seed: seed)) != decision {
        faults.append(
            Fault(rule: "same answer", detail: "another order of the same jobs changes the decision"))
    }
    let after = carriedOut(decision, on: snapshot, later: false)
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
    // A break or a close is worth it only if the job it was for starts next.
    let beneficiaries = Set(decision.breaks.values).union(decision.close.values)
    var missing = beneficiaries
    var current = snapshot
    var step = decision
    for _ in 0..<4 where !missing.isEmpty {
        current = carriedOut(step, on: current, later: true)
        step = Scheduler.decide(current)
        // Something ahead of it may take the room instead.
        missing = missing.filter { id in
            let ahead = decision.line.prefix { $0 != id }
            return !step.start.contains { $0 == id || ahead.contains($0) }
        }
    }
    for id in missing {
        let isBreak = decision.breaks.values.contains(id)
        faults.append(
            Fault(
                rule: isBreak ? "break that isn't used" : "close that isn't used",
                detail: "\(id) doesn't start"))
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
        attempt { $0.jobs[index].guestOf = nil }
        attempt {
            if $0.jobs[index].isRendering { $0.jobs[index].phase = .rendering(breakFor: nil) }
        }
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
        for seed in 1...max(900, nights * 5) {
            var snapshot = randomSnapshot(seed: seed)
            findings.add(faults(in: snapshot, seed: seed), seed: seed, snapshot)
            // What comes right after, and once renders have stopped and programs have closed.
            for later in [false, true] {
                let next = carriedOut(Scheduler.decide(snapshot), on: snapshot, later: later)
                findings.add(faults(in: next, seed: seed), seed: seed, next)
            }
            // The service remembers since when a job is at the front. Let it have waited a while.
            let front = Scheduler.decide(snapshot).front
            guard let index = snapshot.jobs.firstIndex(where: { $0.id == front }) else { continue }
            snapshot.jobs[index].frontSince = snapshot.now.addingTimeInterval(seed % 2 == 0 ? -2400 : -600)
            findings.add(faults(in: snapshot, seed: seed), seed: seed, snapshot)
        }
        findings.report()
    }

    @Test("Automatic jobs never change the order of jobs placed by hand")
    func handOrderStands() {
        for seed in 1...max(400, nights) {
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
    var closedForVisitor = false

    init(_ number: Int, added: Double) {
        id = JobID(number)
        self.added = added
    }

    var work: Double { loading + Double(frames) * frameTime }
    var isRunning: Bool { if case .running = state { true } else { false } }
    var used: Int64 { isLoaded ? (isLoading ? memory / 4 : memory) : 0 }

    func quickTime(at now: Double, window: Double) -> Double {
        given.reduce(0) { $0 + max(0, min($1.to, now) - max($1.from, now - window)) }
    }

    func facts(at now: Double, limits: Limits) -> JobFacts {
        let phase: JobFacts.Phase =
            switch state {
            case .running: .rendering(breakFor: askedFor)
            case .onBreak, .closing: .onBreak(loaded: isLoaded)
            case .waiting, .done: .waiting
            }
        let left = Double(frames - framesDone) * frameTime + (isLoaded && !isLoading ? 0 : loading)
        return JobFacts(
            id: id, phase: phase, workload: workload, placement: placement,
            placedAt: start.addingTimeInterval(added), waitingSince: start.addingTimeInterval(added),
            frontSince: frontSince.map(start.addingTimeInterval), memoryNeed: isMeasured ? memory : nil,
            memoryUsed: used,
            forecast: isForecastKnown ? .seconds(left) : (canBreak ? .needsTrial : .unknown),
            loadingTime: loading, canBreak: canBreak,
            quickTimeGiven: quickTime(at: now, window: limits.quickWindow), guestOf: isRunning ? host : nil,
            waitsFor: waitsFor)
    }
}

/// Carries out decisions the way the rules describe it, and watches what that does over time.
private struct SimulatedService {
    var limits = Limits()
    var total: Int64 = 64 << 30
    /// What other programs hold, and since when.
    var otherApps: [(from: Double, memory: Int64)] = []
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
        // A program that closes has to be gone before the free memory means anything.
        if present.contains(where: { if case .closing = $0.state { true } else { false } }) { return false }
        let system = otherApps.last { $0.from <= now }?.memory ?? 6 << 30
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
            job.closedForVisitor = self.job(other).map(isVisitor) ?? false
        }
        for job in present where job.isRunning {
            if job.askedFor == nil, decision.breaks[job.id] != nil { breaks += 1 }
            job.askedFor = decision.breaks[job.id]
        }
        let usedBefore = Dictionary(uniqueKeysWithValues: present.map { ($0.id, $0.used) })
        let takesMemory = decision.start.contains { job($0).map { $0.used < $0.memory } ?? false }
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
        // Once every program has taken what it needs, enough has to be left, whatever comes to it later.
        let growth = running.reduce(0) { $0 + $1.memory - usedBefore[$1.id, default: 0] }
        if takesMemory, running.allSatisfy(\.isMeasured), free - growth < limits.memoryToKeepFree {
            report("only \((free - growth) >> 20) MB would be free")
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
            // Loading the scene again is part of what the quick job cost.
            if job.closedForVisitor { job.given.append((now, now + job.loading)) }
            job.closedForVisitor = false
        }
        longestShare = max(longestShare, job.quickTime(at: now + job.loading, window: limits.quickWindow))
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

/// Other programs that open and close all the time, between 3 and 12 GB.
private func busyMac(until end: Double, using random: inout SeededRandom) -> [(from: Double, memory: Int64)] {
    stride(from: 0, to: end, by: 1100).map { ($0, random.gigabytes(3...12)) }
}

private let hour = 3600.0

@Suite("Scheduler over time")
struct SchedulerOverTimeTests {
    @Test("Every Automatic job starts, though new ones keep coming", arguments: UInt64(1)...3)
    func nobodyStarves(seed: UInt64) {
        var random = SeededRandom(seed: seed)
        let end = 24 * hour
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
        service.otherApps = busyMac(until: end, using: &random)
        service.run(until: end)
        #expect(service.problems.isEmpty, "seed \(seed)\n\(service.problems.joined(separator: "\n"))")

        let longest = service.jobs.map(\.work).max()!
        for job in service.jobs {
            // What was ahead when it came, slowed down by quick jobs, plus one render that had already gone
            // around it, and twice the patience.
            let ahead = service.jobs.filter { $0.added < job.added && ($0.end ?? .infinity) > job.added }
            let bound =
                1.5 * ahead.reduce(0) { $0 + $1.work } + 2 * longest + 2 * service.limits.frontPatience
            let wait = (job.firstStart ?? end) - job.added
            #expect(
                wait <= bound,
                "seed \(seed): job \(job.id) waited \(Int(wait)) s, at most \(Int(bound)) s is fair")
        }
    }

    @Test("A job that needs the whole Mac gets it", arguments: [true, false], UInt64(1)...2)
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
        service.otherApps = busyMac(until: 12 * hour, using: &random).map {
            ($0.from, min($0.memory, 10 << 30))
        }
        service.run(until: 12 * hour)
        #expect(service.problems.isEmpty, "seed \(seed)\n\(service.problems.joined(separator: "\n"))")
        // Its patience, then the longest of the others, then what a render may lose to quick jobs.
        let bound = service.limits.frontPatience + small.map(\.work).max()! + service.limits.quickShare
        let wait = (big.firstStart ?? .infinity) - big.added
        #expect(wait <= bound + 60, "seed \(seed): it waited \(wait) s, at most \(bound) s is fair")
    }

    enum Visitors: CaseIterable { case fitBeside, needTheMemory, needTrials }

    @Test("Quick jobs get in, and keep to their share", arguments: Visitors.allCases, UInt64(1)...2)
    func quickJobsKeepToTheirShare(visitors: Visitors, seed: UInt64) throws {
        var random = SeededRandom(seed: seed)
        let long = SimulatedJob(1, added: 0)
        long.frames = 600
        long.frameTime = 70
        long.loading = 90
        long.memory = 40 << 30
        // Far more quick work than the share allows.
        let quick = arrivals(every: 200, until: 6 * hour, from: 10, using: &random) { job, random in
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
        service.run(until: 6 * hour)
        #expect(service.problems.isEmpty, "seed \(seed)\n\(service.problems.joined(separator: "\n"))")
        // A break can last a few seconds longer than planned, while a program closes.
        #expect(
            service.longestShare <= service.limits.quickShare + 30,
            "seed \(seed): \(service.longestShare) s")
        let visits =
            visitors == .needTrials ? quick.count { $0.isForecastKnown } : quick.count { $0.end != nil }
        #expect(visits >= 8, "seed \(seed): only \(visits) quick jobs got in over six hours")
        #expect(long.framesDone > 225, "seed \(seed): the long render drew only \(long.framesDone) frames")
    }

    @Test("A busy day with every placement", arguments: UInt64(1)...max(4, nights / 8))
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
        service.otherApps = busyMac(until: 2 * end, using: &random)
        service.run(until: 2 * end)
        #expect(service.problems.isEmpty, "seed \(seed)\n\(service.problems.joined(separator: "\n"))")
        // Nothing new comes on the second day, so everything gets done, Background too.
        let left = service.jobs.filter { $0.end == nil }.map(\.id)
        #expect(left.isEmpty, "seed \(seed): \(left) never finished")
        #expect(
            service.longestShare <= service.limits.quickShare + 30,
            "seed \(seed): \(service.longestShare) s")
    }
}

// MARK: - Edge cases

/// Small queues where two rules meet.
@Suite("Scheduler edge cases")
struct SchedulerEdgeCaseTests {
    private func job(
        _ number: Int, age: Double, _ placement: Placement = .automatic, _ phase: JobFacts.Phase = .waiting,
        workload: Workload = .graphics, need: Int64? = 1, used: Int64? = nil, seconds: Double = 7200,
        loading: Double = 0, given: Double = 0
    ) -> JobFacts {
        let holds = phase != .waiting && phase != .onBreak(loaded: false)
        return JobFacts(
            id: JobID(number), phase: phase, workload: workload, placement: placement,
            placedAt: start.addingTimeInterval(-age), waitingSince: start.addingTimeInterval(-age),
            memoryNeed: need.map { $0 << 30 }, memoryUsed: (holds ? used ?? need ?? 1 : 0) << 30,
            forecast: .seconds(seconds), loadingTime: loading, canBreak: true, quickTimeGiven: given)
    }

    /// A Mac with 64 GB, of which 8 stay free.
    private func decide(
        _ jobs: JobFacts..., free: Int64 = 50, graphicsJobs: Int = 1, order: LineOrder = .automatic
    ) -> Scheduler.Decision {
        var limits = Limits()
        limits.graphicsJobs = graphicsJobs
        return Scheduler.decide(
            QueueSnapshot(
                now: start,
                mac: MacState(totalMemory: 64 << 30, freeMemory: free << 30), limits: limits,
                order: order, jobs: jobs))
    }

    private let rendering = JobFacts.Phase.rendering(breakFor: nil)
    private let open = JobFacts.Phase.onBreak(loaded: true)
    private let closed = JobFacts.Phase.onBreak(loaded: false)

    @Test("A render on a break that is put on hold stays there")
    func holdWhileOnBreak() {
        let decision = decide(job(1, age: 900, .byHand(.hold), open))
        #expect(decision.start == [])
        #expect(decision.waiting[JobID(1)] == .onHold)
    }

    @Test("A program that can't carry on closes when others need its memory")
    func memoryOfAStuckProgram() {
        // Too big for this Mac by now.
        let tooBig = decide(job(1, age: 900, .automatic, open, need: 57), job(2, age: 100, need: 2), free: 2)
        // It still has 30 GB to take, and other programs leave 24.
        let growing = decide(
            job(1, age: 900, .automatic, open, need: 50, used: 20), job(2, age: 100, need: 25), free: 32)
        #expect(tooBig.close == [JobID(1): JobID(2)])
        #expect(growing.close == [JobID(1): JobID(2)])
    }

    @Test("A guest counts the reload of the render it holds up")
    func reloadCounts() {
        // 450 s given, 100 s for the guest and 90 s to load again are more than 600 s.
        let decision = decide(
            job(1, age: 4000, .automatic, closed, need: 40, loading: 90, given: 450),
            job(2, age: 100, need: 20, seconds: 100), free: 58)
        #expect(decision.start == [JobID(1)])
    }

    @Test("Go first starts beside a render when there is room")
    func goFirstNeedsNoBreak() {
        let decision = decide(
            job(1, age: 100, .byHand(.next), need: 45), job(2, age: 50, .first, need: 10),
            job(3, age: 300, .automatic, rendering, need: 20), free: 36, graphicsJobs: 3)
        #expect(decision.start == [JobID(2)])
        #expect(decision.breaks == [:])
    }

    @Test("Go first on a paused render comes before other paused renders")
    func goFirstWhileOnBreak() {
        let decision = decide(job(1, age: 900, .automatic, open), job(2, age: 100, .first, open))
        #expect(decision.start == [JobID(2)])
    }

    @Test("A job isn't started only to stop for Go first")
    func byHandAndGoFirst() {
        let first = job(2, age: 200, .first)
        let decision = decide(job(1, age: 100, .byHand(.next)), first)
        let next = decide(job(1, age: 100, .byHand(.next), rendering), first)
        #expect(decision.start == [JobID(2)] || next.breaks == [:])
    }

    @Test("A job right behind another keeps its place while that one starts")
    func placeBehindIsKept() {
        let decision = decide(
            job(1, age: 900), job(2, age: 300, .byHand(.after(JobID(1)))), job(3, age: 200), graphicsJobs: 2)
        #expect(!decision.start.contains(JobID(3)))
    }

    @Test("Next in line keeps its room while a program closes")
    func roomWhileClosing() {
        let decision = decide(
            job(1, age: 9000, .automatic, open, need: 34, seconds: 1200),
            job(2, age: 100, .first, workload: .processor, need: 27, seconds: 276),
            job(3, age: 1400, .byHand(.next), need: 19), job(4, age: 3500, need: 2), free: 21)
        #expect(decision.start == [])
    }

    @Test("A render placed next keeps its place while its own program closes")
    func placeOfAClosingProgram() {
        // Job 3 is quick and needs the memory of the paused render. Nothing in the background may go in meanwhile.
        let decision = decide(
            job(1, age: 8000, .byHand(.next), open, need: 14, seconds: 480),
            job(2, age: 20000, .background, need: 12, seconds: 320),
            job(3, age: 10, workload: .processor, need: 36, seconds: 200), free: 42)
        #expect(decision.close == [JobID(1): JobID(3)])
        #expect(decision.start == [])
    }

    @Test("A break that is called off no longer keeps room for anyone")
    func breakCalledOff() {
        // Job 1 was asked to stop for job 2. By now it is almost done, so it carries on, and job 3 fits beside it.
        let decision = decide(
            job(
                1, age: 9000, .automatic, .rendering(breakFor: JobID(2)), workload: .processor, need: 43,
                seconds: 200), job(2, age: 100, need: 14, seconds: 200), job(3, age: 5000, need: 5), free: 17)
        #expect(decision.breaks == [:])
        #expect(decision.start == [JobID(3)])
    }

    @Test("A break that moves to another job gives up the room it kept")
    func breakMovesToAnotherJob() {
        // Job 1 was asked to stop for job 2, which fits without that. Then nothing keeps job 4 from starting.
        let decision = decide(
            job(1, age: 9000, .background, .rendering(breakFor: JobID(2)), workload: .processor, need: 6),
            job(2, age: 10, .first, need: 21), job(3, age: 5000, workload: .processor, need: 26),
            job(4, age: 100, workload: .processor, need: 10), free: 51, graphicsJobs: 2)
        #expect(decision.start.contains(JobID(2)))
        #expect(!decision.waiting.values.contains(.roomKeptFor(JobID(2))))
    }

    @Test("Planning a break doesn't change why a job placed behind another waits")
    func reasonsWhilePlanningABreak() {
        // Job 1 stops for job 4. Job 3 still waits for job 2 to start, whatever the memory looks like then.
        let decision = decide(
            job(1, age: 9000, .automatic, rendering, need: 6),
            job(2, age: 1000, workload: .processor, need: 20),
            job(3, age: 20000, .byHand(.after(JobID(2))), workload: .processor, need: 24),
            job(4, age: 11000, .first, need: 21), free: 54)
        #expect(decision.breaks == [JobID(1): JobID(4)])
        #expect(decision.waiting[JobID(3)] == .turn(after: JobID(2)))
    }

    @Test("Only as many programs close as are needed")
    func closesNoMoreThanNeeded() {
        let decision = decide(
            job(1, age: 900, .automatic, open, need: 30), job(2, age: 800, .automatic, open, need: 7),
            job(3, age: 100, .first, need: 20), free: 15)
        #expect(decision.close == [JobID(1): JobID(3)])
    }

    @Test("A quick job that goes around an older one is counted")
    func quickJobPassesUncounted() {
        // Two places: the paused render takes one. The other belongs to job 2, which has waited longer.
        let decision = decide(
            job(1, age: 900, .automatic, open), job(2, age: 800), job(3, age: 100, seconds: 200),
            graphicsJobs: 2)
        #expect(decision.start.contains(JobID(2)) || !decision.guests.isEmpty)
    }

    @Test("Background doesn't start when another job could use the Mac")
    func backgroundWaits() {
        let decision = decide(
            job(1, age: 900, .background, rendering, workload: .processor, need: 8),
            job(2, age: 800, need: nil),
            job(3, age: 100, .background))
        #expect(decision.breaks == [JobID(1): JobID(2)])
        #expect(decision.start == [])
    }

    @Test("In a fixed order, too, a job that is too big says so")
    func tooBigInAFixedOrder() {
        let decision = decide(
            job(1, age: 900, .automatic, rendering), job(2, age: 800), job(3, age: 100, need: 60),
            order: .asAdded)
        #expect(decision.waiting[JobID(3)] == .tooBig(needs: 60 << 30, most: 56 << 30))
    }
}
