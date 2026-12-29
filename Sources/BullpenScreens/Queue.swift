import BullpenCore
import BullpenProtocol
import Foundation
import Observation

/// What the app knows about the queue and the Mac. It asks the service about once a second while a window is on screen.
@MainActor @Observable
public final class Queue {
    public enum Connection: Equatable {
        case looking, connected
        case notRunning
        case refused(String)
    }
    public enum Screen: String, CaseIterable, Sendable { case live, mac }

    private(set) var connection = Connection.looking
    private(set) var status: StatusAsk.Answer?
    private(set) var mac: MacReport?
    private(set) var issues: IssuesAsk.Answer?
    /// The job on screen with all its details.
    private(set) var shown: JobReport?
    /// Every finished frame of that job.
    private(set) var frameTimes: [JobReport.Details.FrameTime] = []
    /// Why the last thing somebody asked for didn't happen.
    var problem: String?
    public var screen = Screen.live {
        didSet { if screen != oldValue { macReadAt = nil } }
    }
    /// The job somebody picked. Otherwise the app follows whatever is rendering.
    private(set) var picked: JobID?

    private let service: any Answering
    private var macReadAt: ContinuousClock.Instant?
    private var issuesReadAt: ContinuousClock.Instant?
    /// What `frameTimes` is for.
    private var timesFor: Times?
    private struct Times: Equatable {
        var job: JobID
        var done: Int?
        /// When the last one finished. A frame that is rendered again changes only this.
        var last: Date?
        init(_ report: JobReport) {
            (job, done, last) = (report.job, report.framesDone, report.latestFrame?.at)
        }
    }
    /// The pause between two looks.
    private var nap: Task<Void, Never>?

    public init(_ service: any Answering) { self.service = service }

    // MARK: What to show

    var rendering: [JobReport] { status?.rendering ?? [] }
    /// The one that starts next, as far as nobody has to do something first.
    var next: JobReport? {
        status?.line.first { $0.needsAnswer != true && $0.state != .held }
    }
    var waiting: [JobReport] { (status?.line ?? []).filter { $0.job != next?.job } }
    var ended: [JobReport] { status?.ended ?? [] }
    private var everyJob: [JobReport] { rendering + (status?.line ?? []) + ended }

    /// The picked job, or else what renders, what comes next, and what ended last.
    var current: JobID? { picked ?? (rendering.first ?? next ?? waiting.first ?? ended.first)?.job }

    /// How many unfinished jobs each sender has, the busiest one first.
    var senders: [(name: String, jobs: Int)] {
        Dictionary(grouping: rendering + (status?.line ?? []), by: \.submittedBy)
            .map { ($0.key, $0.value.count) }.sorted { ($1.1, $0.0) < ($0.1, $1.0) }
    }

    /// Shows a job on the Live screen, wherever it was named.
    func open(_ job: JobID) {
        screen = .live
        pick(job)
    }

    func pick(_ job: JobID) {
        // Whoever picks the render that is running wants to go on with the next one afterwards.
        picked = job == rendering.first?.job ? nil : job
        if shown?.job != job {
            shown = everyJob.first { $0.job == job }
            frameTimes = []
            timesFor = nil
        }
        lookNow()
    }

    // MARK: Asking

    /// Runs for as long as a window shows the queue.
    public func follow() async {
        while !Task.isCancelled {
            await look()
            let length = Duration.seconds(connection == .connected ? 1 : 2)
            let nap = Task { _ = try? await Task.sleep(for: length) }
            self.nap = nap
            await withTaskCancellationHandler {
                await nap.value
            } onCancel: {
                nap.cancel()
            }
        }
    }

    /// Looks again right away, and then goes on at the usual pace.
    private func lookNow() { nap?.cancel() }

    /// Asks for everything that is on screen once.
    func look() async {
        do {
            let status = try await service.ask(StatusAsk())
            if self.status != status { self.status = status }
            connection = .connected
            if let job = current {
                try await lookAt(job)
            } else {
                (shown, frameTimes, timesFor) = (nil, [], nil)
            }
            let isDue = macReadAt.map { ContinuousClock.now - $0 > .milliseconds(2500) } ?? true
            if isDue {
                let isInFull = screen == .mac
                mac = try await service.ask(MacAsk(programs: isInFull, history: isInFull))
                macReadAt = .now
            }
            if screen == .mac, issuesReadAt.map({ ContinuousClock.now - $0 > .seconds(20) }) ?? true {
                issues = try await service.ask(IssuesAsk())
                issuesReadAt = .now
            }
        } catch let why as Client.Unreachable {
            // What was on screen may be wrong by now.
            (status, shown, mac, issues, macReadAt, issuesReadAt) = (nil, nil, nil, nil, nil, nil)
            (frameTimes, timesFor) = ([], nil)
            switch why {
            case .notRunning: connection = .notRunning
            case .notAllowed: connection = .refused("This app isn't allowed to reach the Bullpen service.")
            case .other(let reason): connection = .refused(reason)
            }
        } catch let refusal as Problem where refusal.code == .versionMismatch {
            connection = .refused(refusal.message)
        } catch {
            // One answer that can't be read. The next look may do better.
        }
    }

    private func lookAt(_ job: JobID) async throws {
        // An older job is in no list, and then it is the last answer that says it.
        let known = everyJob.first { $0.job == job } ?? (shown?.job == job ? shown : nil)
        // All frame times can be a long list, so only when there are new ones.
        let isNew = timesFor == nil || timesFor != known.map(Times.init)
        do {
            let report = try await service.ask(ShowAsk(job: job, everyFrame: isNew))
            // Somebody may have picked another one meanwhile.
            guard current == job else { return }
            if shown != report { shown = report }
            if isNew {
                frameTimes = (report.details?.frameTimes ?? []).sorted { $0.frame < $1.frame }
                timesFor = Times(report)
            }
        } catch let refusal as Problem where refusal.code == .noSuchJob {
            (shown, picked) = (nil, nil)
        }
    }

    // MARK: Changing

    /// The person at this Mac. They may change every job.
    private static let person = Sender(name: "You", isPerson: true)

    func control(_ job: JobID, _ action: ControlAsk.Action) async {
        await change { try await $0.ask(ControlAsk(job: job, action: action, sender: Self.person)) }
    }
    func place(_ job: JobID, _ placement: Placement) async {
        await change { try await $0.ask(PriorityAsk(job: job, placement: placement, sender: Self.person)) }
    }

    /// Moves a waiting job one place up or down in line.
    func move(_ job: JobID, by step: Int) async {
        guard let placement = placement(moving: job, by: step) else { return }
        await place(job, placement)
    }

    /// Where a job has to stand to swap places with its neighbor. `nil` at the ends of the line.
    func placement(moving job: JobID, by step: Int) -> Placement? {
        // Behind one that needs somebody, or that is paused, a job would wait for as long as that does.
        let line = (status?.line ?? []).filter { $0.state == .waiting && $0.needsAnswer != true }.map(\.job)
        guard let place = line.firstIndex(of: job), line.indices.contains(place + step) else { return nil }
        let target = step > 0 ? place + step : place + step - 1
        return target < 0 ? .byHand(.next) : .byHand(.after(line[target]))
    }

    private func change(_ work: (any Answering) async throws -> JobReport) async {
        do {
            let report = try await work(service)
            problem = nil
            if shown?.job == report.job { shown?.state = report.state }
        } catch let refusal as Problem {
            problem = refusal.message
        } catch {
            problem = "The Bullpen service can't be reached, so nothing was changed."
        }
        lookNow()
    }
}
