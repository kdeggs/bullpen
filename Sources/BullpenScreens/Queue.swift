import BullpenCore
import BullpenMac
import BullpenProtocol
import BullpenSetup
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
    public enum Screen: String, CaseIterable, Sendable {
        case live, frames, history, mac, settings, new
    }

    private(set) var connection = Connection.looking
    private(set) var status: StatusAsk.Answer?
    private(set) var mac: MacReport?
    /// When the queue was last asked about. A time that counts up is read from it, so that every look moves it on.
    private(set) var lookedAt = Date()
    private(set) var issues: IssuesAsk.Answer?
    private(set) var space: SpaceAsk.Answer?
    private var spaceRead: Task<Void, Never>?
    /// What somebody looks for. While there is something, the results stand in the place of the queue.
    var search = ""
    /// How often somebody left the search field with Escape. The keys then belong to the screen again.
    var leftSearch = 0
    private(set) var found: FindAsk.Answer?
    /// What `found` answers. Somebody may have typed on since.
    private var foundFor = ""
    /// A frame that somebody searched for, shown instead of the newest one of its job.
    private var pickedFound: FindAsk.Frame?
    var pickedOlderFrame: JobReport.LatestFrame? { pickedFound?.job == current ? pickedFound?.frame : nil }
    func showNewestFrame() {
        (pickedFound, wantedFrame) = (nil, nil)
        // Goes on with the next render again, as before the search.
        if let running = rendering.first?.job, running == picked { picked = nil }
    }
    /// The job whose log is open.
    var logOf: OpenLog?
    struct OpenLog: Identifiable {
        var job: JobReport
        var id: JobID { job.job }
    }
    /// The frames of the job that is shown, on the Frames screen.
    var frames = FrameList()
    /// What was on screen for the jobs that somebody looked at last, so that going back to one shows it at once.
    @ObservationIgnored private var seen = Seen()
    /// The videos that somebody makes from the frames of a job, on the Frames screen.
    private var exports: [JobID: VideoExporting] = [:]
    let playback = Playback()
    /// The tests with the same name as the job on the Live screen.
    let tests = TestSeries()
    /// What somebody has filled in for a new job. It stays while they look at another screen.
    var draft = NewRender()
    /// The form as it was before somebody changed anything in it.
    @ObservationIgnored private var draftBefore = NewRender()
    private var emptyDraft: NewRender {
        var empty = NewRender()
        (empty.hasUsualPlace, empty.plugins) = (draft.hasUsualPlace, draft.plugins)
        return empty
    }
    private func start(with new: NewRender) { (draft, draftBefore) = (new, new) }
    /// Whether the form can be filled in anew. Nothing that somebody has typed goes without a question.
    private func letsGoOfDraft(_ question: Question) async -> Bool {
        (draftBefore.hasUsualPlace, draftBefore.plugins) = (draft.hasUsualPlace, draft.plugins)
        return draft == draftBefore ? true : await confirms(question)
    }
    func clearDraft() async {
        guard await letsGoOfDraft(.clearingForm) else { return }
        start(with: emptyDraft)
        problem = nil
    }
    /// Opens the form with everything that the job was added with.
    func submitAgain(_ job: JobID) async {
        await tell {
            let report = try await $0.ask(ShowAsk(job: job, again: true))
            guard let again = report.again else {
                throw Problem(
                    .notPossibleNow,
                    "The running Bullpen service is an older version that can't do this. Update it in Settings."
                )
            }
            guard await letsGoOfDraft(.init(fillingInFrom: report.name)) else { return }
            var new = emptyDraft
            new.fill(from: report, again, path: NewRender.searchPath())
            start(with: new)
            screen = .new
        }
    }
    private(set) var presets: [Preset] = []
    private(set) var plugins: [PluginReport] = [] {
        didSet { if draft.plugins != plugins { draft.plugins = plugins } }
    }
    /// New versions of Bullpen. It outlasts a service that is away, because an update ends it for a moment.
    private(set) var updates: UpdateReport?
    /// Whether the service is only gone because it is being replaced.
    var isUpdating: Bool {
        (updates?.progress ?? onRecord)?.state.isUnderWay == true
    }
    /// The version that is being installed.
    var coming: String { (updates?.progress ?? onRecord)?.version ?? "" }
    /// What the files say, for an app that never heard of the update from the service.
    private var onRecord: UpdateReport.Progress?
    /// How far an update is, as long as somebody is at it. The files say it while the service is away.
    @ObservationIgnored var updateOnRecord: () -> UpdateReport.Progress? = {
        let folder = UpdateFolder(home: BullpenHome())
        return folder.isClaimed ? folder.progress : nil
    }
    /// Hears that a newer version stands in the place of this app, as soon as nothing would be lost by opening it again.
    @ObservationIgnored public var onReplaced: (@MainActor () -> Void)?
    private var isReplaced: Bool {
        updates.map { $0.progress?.state == .updated && Reopening.isDue(for: $0.version) } ?? false
    }
    /// Whether something here would be lost with that.
    var isInUse: Bool {
        return draft != emptyDraft || isExporting || openForms > 0 || !changes.isEmpty || !search.isEmpty
            || notes.values.contains(where: \.isChanged)
            || playback.isOpen
    }
    /// Videos are made in this app, so they end with it.
    var isExporting: Bool { exports.values.contains(where: \.isRunning) }
    /// Returns once nothing unfinished is left on the drives.
    func cancelExports() async {
        for export in exports.values where export.isRunning {
            export.cancel()
            await export.wait()
        }
    }
    /// How many places are on screen in which somebody fills something in.
    @ObservationIgnored var openForms = 0
    /// Whether opening this app again would bring the version that the service has.
    var canReopen: Bool { updates.map { Reopening.isDue(for: $0.version) } ?? false }
    /// By name, as the service has them.
    private(set) var settings: [String: SettingsAsk.Setting] = [:]
    /// What waits for the owner, with what it would change.
    private(set) var requests: [ChangeRequest] = []
    /// The request somebody is looking at.
    private(set) var pickedRequest: Int?
    /// The test frame somebody is looking at.
    var pickedFrame: Int?
    /// The job on screen with all its details.
    private(set) var shown: JobReport?
    /// Every finished frame of that job.
    private(set) var frameTimes: [JobReport.Details.FrameTime] = []
    /// Why the last thing somebody asked for didn't happen.
    var problem: String?
    public var screen = Screen.live {
        didSet {
            guard screen != oldValue else { return }
            macReadAt = nil
            if oldValue == .frames { playback.close() }
            // Not only with the next regular look, which can be a second away.
            lookNow()
            // Elsewhere the app goes on with whatever renders.
            if oldValue == .frames, isHeldByFrames { (picked, isHeldByFrames) = (nil, false) }
        }
    }
    /// The job whose box for changes is open. It stays on screen until the box is closed, also when the next one begins.
    var writingAbout: JobID?
    /// What somebody has written about each job, until they send it.
    var changes: [JobID: String] = [:]
    func requestChanges(in job: JobID) async {
        guard let words = changes[job] else { return }
        await control(job, .cancel, why: "Changes requested: \(words)")
        // If it was refused, the box stays open, and nothing that was typed is lost.
        guard problem == nil else { return }
        changes[job] = nil
        if writingAbout == job { writingAbout = nil }
    }
    /// The notes of the job on screen, and of others whose note isn't saved yet.
    private(set) var notes: [JobID: NoteDraft] = [:]
    @ObservationIgnored private var noteTimers: [JobID: Task<Void, Never>] = [:]
    /// How long nobody has to type before a note is saved.
    @ObservationIgnored var noteDelay = Duration.seconds(1)
    /// Whether the yellow notice has to say what the note is, because its field isn't on screen.
    var hidesNoteBox: Bool { request != nil }
    func type(note text: String, on job: JobID) {
        guard notes[job] != nil, notes[job]?.text != text else { return }
        notes[job]?.type(text)
        saveNoteSoon(of: job)
    }
    private func saveNoteSoon(of job: JobID) {
        noteTimers[job]?.cancel()
        noteTimers[job] = Task { [noteDelay] in
            guard (try? await Task.sleep(for: noteDelay)) != nil else { return }
            noteTimers[job] = nil
            await saveNote(of: job)
        }
    }
    func saveNote(of job: JobID) async {
        noteTimers[job]?.cancel()
        noteTimers[job] = nil
        guard let note = notes[job], note.canSave else { return }
        let words = note.words
        notes[job]?.startSaving()
        do {
            if await service.version?.includes(NoteAsk.comparesSince) != true {
                // This service would overwrite a newer note, so only the app can notice one.
                let now = try await service.ask(ShowAsk(job: job)).note ?? ""
                guard now == note.known else { throw Problem(.noteChanged, "The note has changed") }
            }
            _ = try await service.ask(
                NoteAsk(job: job, note: words, sender: Self.person, replaces: note.known))
            notes[job]?.saved(words)
            if shown?.job == job { shown?.note = words.isEmpty ? nil : words }
            // Somebody has typed on.
            if notes[job]?.canSave == true { saveNoteSoon(of: job) }
        } catch let refusal as Problem where refusal.code == .noteChanged {
            let now = try? await service.ask(ShowAsk(job: job))
            notes[job]?.failed(nil)
            if let now { notes[job]?.heard(now.note) }
        } catch let refusal as Problem where refusal.code == .noSuchJob {
            notes[job] = nil
        } catch let refusal as Problem {
            notes[job]?.failed(Reading.sentence(refusal.message))
        } catch {
            notes[job]?.failed("The Bullpen service can't be reached.", waitsForService: true)
        }
    }
    func useNewerNote(on job: JobID) { notes[job]?.useNewer() }
    func keepMyNote(on job: JobID) async {
        notes[job]?.keepMine()
        await saveNote(of: job)
    }
    /// Whether a note is typed and neither saved nor refused.
    var hasUnsavedNotes: Bool { notes.values.contains { $0.isSaving || $0.canSave && $0.problem == nil } }
    /// The jobs whose notes would be lost without this app, for whatever reason they aren't saved.
    var unsavedNotes: [JobID] { notes.filter { $0.value.isSaving || $0.value.isChanged }.keys.sorted() }
    func saveNotes() async { for job in notes.keys { await saveNote(of: job) } }
    private func heard(_ note: String?, on job: JobID, after saves: Int?) {
        // Notes of other jobs can go once they are saved, because the next answer about a job brings its note back.
        for (other, its) in notes where ![job, current, tests.chosen].contains(other) {
            if !its.isChanged, !its.isSaving { notes[other] = nil }
        }
        guard var mine = notes[job] else {
            notes[job] = NoteDraft(note)
            return
        }
        guard mine.saves == saves else { return }
        mine.heard(note)
        if mine != notes[job] { notes[job] = mine }
    }
    /// Whoever looks through the frames of a job stays with it, also when it ends and the next one begins.
    private var isHeldByFrames = false
    /// The job somebody picked. Otherwise the app follows whatever is rendering.
    private(set) var picked: JobID?

    /// Hears about what somebody may want to know, also without a window.
    @ObservationIgnored public var onNews: (@MainActor ([News]) -> Void)?

    /// The last answer that was looked through for news, and when it was asked for. It outlasts a service that is away.
    @ObservationIgnored private var told: (status: StatusAsk.Answer, at: Date)?
    private let service: any Answering
    private var requestsReadAt: ContinuousClock.Instant?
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
    /// The last few jobs that were on screen.
    struct Seen {
        static let most = 8
        private var jobs: [JobID: (report: JobReport, times: [JobReport.Details.FrameTime])] = [:]
        private var lists: [JobID: FrameList] = [:]
        /// The newest at the end.
        private var order: [JobID] = []

        func job(_ job: JobID) -> (report: JobReport, times: [JobReport.Details.FrameTime])? { jobs[job] }
        func has(_ job: JobID) -> Bool { lists[job] != nil }
        /// An empty list if nobody has looked at them yet.
        func frames(of job: JobID, order: FrameList.Order) -> FrameList {
            var list = lists[job] ?? FrameList(order: order)
            (list.filter, list.order) = (.all, order)
            return list
        }
        mutating func keep(_ report: JobReport, _ times: [JobReport.Details.FrameTime]) {
            jobs[report.job] = (report, times)
            use(report.job)
        }
        mutating func keep(_ list: FrameList) {
            guard let job = list.job else { return }
            lists[job] = list
            use(job)
        }
        private mutating func use(_ job: JobID) {
            order.removeAll { $0 == job }
            order.append(job)
            while order.count > Self.most {
                let old = order.removeFirst()
                (jobs[old], lists[old]) = (nil, nil)
            }
        }
    }
    /// The pause between two looks.
    @ObservationIgnored private var nap: Task<Void, Never>?
    @ObservationIgnored private var isLooking = false
    /// Something changed during a look, which may have asked for the old screen.
    @ObservationIgnored private var looksAgain = false

    /// Installs and starts the service, if this app has one in it.
    let setup: Setup

    public init(_ service: any Answering, setup: Setup = Setup()) {
        (self.service, self.setup) = (service, setup)
        tests.onChoice = { [weak self] in self?.lookNow() }
    }

    // MARK: What to show

    var rendering: [JobReport] { status?.rendering ?? [] }
    /// The one that starts next, as far as nobody has to do something first.
    var next: JobReport? {
        status?.line.first { $0.needsAnswer != true && $0.state != .held }
    }
    /// Jobs whose test frames are ready to look at.
    var approvals: [JobReport] { (status?.line ?? []).filter { $0.state == .needsApproval } }
    var waiting: [JobReport] {
        (status?.line ?? []).filter { $0.job != next?.job && $0.state != .needsApproval }
    }
    /// The render somebody paused, while nothing else runs.
    var paused: JobReport? {
        rendering.isEmpty ? (status?.line ?? []).first { $0.state == .paused && $0.startedAt != nil } : nil
    }
    var request: ChangeRequest? { requests.first { $0.id == pickedRequest } }
    var ended: [JobReport] { status?.ended ?? [] }
    private var everyJob: [JobReport] { rendering + (status?.line ?? []) + ended }
    /// As it was heard of last.
    private func report(of job: JobID) -> JobReport? {
        everyJob.first { $0.job == job } ?? (shown?.job == job ? shown : nil)
            ?? pastJobs.first { $0.job == job }
    }

    /// The job of the request that somebody looks at.
    private var asked: JobID? { request.flatMap { $0.job == .noJob ? nil : $0.job } }
    /// The picked job, or else what renders, what comes next, and what ended last.
    var current: JobID? {
        picked ?? writingAbout ?? tests.holds ?? asked
            ?? (rendering.first ?? next ?? approvals.first ?? waiting.first ?? ended.first)?.job
    }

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

    var isSearching: Bool { !search.allSatisfy(\.isWhitespace) }

    /// Whether what is typed now was looked for.
    var hasSearched: Bool { foundFor == search }

    func find() async {
        guard isSearching else {
            (found, foundFor) = (nil, "")
            return
        }
        let text = search
        if foundFor != text { screen = .live }
        let answer = try? await service.ask(FindAsk(text: text))
        guard text == search else { return }
        // Results of something else would look like the answer.
        if answer != nil || foundFor != text { found = answer }
        foundFor = text
    }

    func openFirstFound() async {
        if !hasSearched { await find() }
        guard hasSearched else { return }
        if let job = found?.jobs.first {
            open(job.job)
        } else if let frame = found?.frames.first {
            open(frame)
        }
    }

    func open(_ found: FindAsk.Frame) {
        open(found.job)
        // The screen stays with this job, also if it renders now and ends.
        (picked, pickedFound) = (found.job, found)
    }

    func openLog(of job: JobID) async {
        open(job)
        if let report = try? await service.ask(ShowAsk(job: job)) { logOf = OpenLog(job: report) }
    }

    /// All lines after this one, however many there are.
    func log(of job: JobID, after: Int?) async throws -> [LogAsk.Line] {
        var lines: [LogAsk.Line] = []
        while true {
            let answer = try await service.ask(LogAsk(job: job, after: lines.last?.number ?? after))
            lines += answer.lines
            if answer.isCut != true || answer.lines.isEmpty { return lines }
        }
    }

    /// Shows a request beside the job it is about.
    func pick(_ request: ChangeRequest) {
        screen = .live
        // Beside one that is about Bullpen itself, whatever renders stays on screen.
        if request.job != .noJob { pick(request.job) }
        pickedRequest = request.id
        // The request is shown in the right column, which the full window hides.
        tests.isFull = false
    }

    func pick(_ job: JobID) {
        (pickedRequest, pickedFound, wantedFrame) = (nil, nil, nil)
        // Whoever picks the render that is running wants to go on with the next one afterwards.
        (picked, isHeldByFrames) = (job == rendering.first?.job ? nil : job, false)
        if writingAbout != job { writingAbout = nil }
        tests.leave(for: job)
        if frames.job != job {
            frames = seen.frames(of: job, order: frames.order)
            playback.close()
        }
        if shown?.job != job {
            let now = report(of: job) ?? (found?.jobs ?? []).first { $0.job == job }
            let before = seen.job(job)
            shown = now
            // The rest is a moment old, and the answer is on its way.
            shown?.details = now?.details ?? before?.report.details
            (frameTimes, timesFor) = (before?.times ?? [], nil)
        }
        lookNow()
    }

    // MARK: Asking

    /// How many windows and menus show the queue right now.
    private var viewers = 0

    /// Asks more often while somebody looks. Returns when they don't any more.
    func whileShown() async {
        viewers += 1
        defer { viewers -= 1 }
        lookNow()
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    }

    /// Runs for as long as the app does. Without a window it still keeps the menu bar item and notifications up to date.
    public func follow() async {
        while !Task.isCancelled {
            isLooking = true
            await look()
            isLooking = false
            if looksAgain {
                looksAgain = false
                continue
            }
            let length = Duration.seconds(viewers == 0 ? 10 : connection == .connected ? 1 : 2)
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
    private func lookNow() {
        if isLooking { looksAgain = true } else { nap?.cancel() }
    }

    /// Asks for everything that is on screen once.
    func look() async {
        let began = Date()
        do {
            let status = try await service.ask(StatusAsk())
            let news = News.between(told, status)
            told = (status, began)
            if self.status != status { self.status = status }
            if !news.isEmpty { onNews?(news) }
            lookedAt = began
            connection = .connected
            for (job, note) in notes where note.waitsForService { await saveNote(of: job) }
            // Nobody can open the box of a job that has ended again, so its words go with it.
            let goingOn = Set(unfinished.map(\.job))
            for job in changes.keys where job != writingAbout && !goingOn.contains(job) { changes[job] = nil }
            if let job = current {
                try await lookAt(job)
            } else {
                (shown, frameTimes, timesFor) = (nil, [], nil)
            }
            if screen == .frames { try await lookAtFrames() }
            try await lookAtRequests()
            let isDue = macReadAt.map { ContinuousClock.now - $0 > .milliseconds(2500) } ?? true
            if isDue {
                let isInFull = screen == .mac
                mac = try await service.ask(MacAsk(programs: isInFull, history: isInFull))
                macReadAt = .now
            }
            if isDue || isUpdating || updates == nil {
                // An older service doesn't know the question.
                if let new = try? await service.ask(UpdatesAsk()), updates != new { updates = new }
                if isReplaced, !isInUse { onReplaced?() }
            }
            if screen == .history { try await lookAtHistory() }
            if screen == .new, isDue { presets = try await service.ask(PresetsAsk()).presets }
            // Once also before somebody opens Settings, so that nothing has to come in while they look.
            if settings.isEmpty || isDue && (screen == .settings || screen == .new) {
                keep(try await service.ask(SettingsAsk()))
                let hasPlace = settings["frames-go-to"].map { $0.value != "scene" } ?? false
                if draft.hasUsualPlace != hasPlace { draft.hasUsualPlace = hasPlace }
            }
            if screen == .settings || screen == .new, isDue {
                plugins = try await service.ask(PluginsAsk()).plugins
            }
            if screen == .mac, issuesReadAt.map({ ContinuousClock.now - $0 > .seconds(20) }) ?? true {
                issues = try await service.ask(IssuesAsk())
                lookAtSpace()
                issuesReadAt = .now
            }
        } catch let why as Client.Unreachable {
            // What was on screen may be wrong by now.
            (status, shown, mac, issues, macReadAt, issuesReadAt) = (nil, nil, nil, nil, nil, nil)
            (history, historyFor) = (nil, nil)
            (frameTimes, timesFor, requests, requestsReadAt) = ([], nil, [], nil)
            tests.leave(for: nil)
            onRecord = updateOnRecord()
            // One after the other, because reading and changing it at once ends the app.
            let last = updates?.progress
            updates?.progress = onRecord ?? (last?.state.isUnderWay == true ? nil : last)
            switch why {
            case .notRunning: connection = .notRunning
            case .notAllowed: connection = .refused("This app isn't allowed to reach the Bullpen service.")
            case .other(let reason): connection = .refused(reason)
            }
        } catch let refusal as Problem where refusal.code == .versionMismatch {
            connection = .refused(refusal.message)
        } catch {
            // This answer couldn't be read. The next one comes in a moment, so nobody has to hear about it.
        }
    }

    // MARK: History

    struct HistoryFilter: Equatable {
        var state: JobReport.State?
        var submittedBy: String?
        var text = ""
        /// More of them come when somebody reaches the end.
        var limit = Self.page
        static let page = 100
        static let most = 1000
        var isOn: Bool { state != nil || submittedBy != nil || !text.allSatisfy(\.isWhitespace) }
    }
    var historyFilter = HistoryFilter() {
        didSet { if historyFilter != oldValue { lookNow() } }
    }
    private(set) var history: HistoryAsk.Answer?
    /// Which filter `history` answers.
    private var historyFor: HistoryFilter?
    var pastJobs: [JobReport] { history?.jobs ?? [] }

    private func lookAtHistory() async throws {
        let filter = historyFilter
        let answer = try await service.ask(
            HistoryAsk(
                state: filter.state, submittedBy: filter.submittedBy, text: filter.text, limit: filter.limit,
                since: historyFor == filter ? history?.version : nil))
        // Somebody may have typed on, or nothing has changed.
        guard filter == historyFilter, answer.jobs != nil else { return }
        (history, historyFor) = (answer, filter)
    }
    func showMoreHistory() {
        guard let history, pastJobs.count < history.count, pastJobs.count >= historyFilter.limit else {
            return
        }
        historyFilter.limit = min(HistoryFilter.most, historyFilter.limit + HistoryFilter.page)
    }

    /// Asks first, and takes one job off every list.
    func remove(_ job: JobReport) async {
        guard await confirms(.init(removing: job.name)) else { return }
        await tell { _ = try await $0.ask(RemoveAsk(job: job.job, sender: Self.person)) }
        await afterRemoving { $0.job == job.job }
    }
    /// The same for all that ended more than some days ago, or for all of them.
    func remove(olderThan days: Int?, now: Date = Date()) async {
        let before =
            days.map { now.addingTimeInterval(-Double($0) * 86400) } ?? now.addingTimeInterval(1)
        var count = 0
        await tell {
            count = try await $0.ask(RemoveAsk(before: before, onlyCounts: true, sender: Self.person)).jobs
        }
        guard problem == nil else { return }
        guard count > 0 else {
            problem =
                days.map { "No job in the history ended more than \($0) days ago" } ?? "The history is empty"
            return
        }
        guard await confirms(.init(removing: count, olderThan: days)) else { return }
        await tell { _ = try await $0.ask(RemoveAsk(before: before, sender: Self.person)) }
        await afterRemoving { $0.hasEnded && ($0.endedAt ?? .distantPast) < before }
    }
    private func afterRemoving(_ isGone: (JobReport) -> Bool) async {
        guard problem == nil else { return }
        // It goes from the screen too.
        if let shown, picked == shown.job, isGone(shown) { picked = nil }
        await look()
    }

    private func lookAtFrames() async throws {
        guard let job = current else { return }
        if picked == nil { (picked, isHeldByFrames) = (job, true) }
        if frames.job != job, seen.has(job) {
            playback.close()
            frames = seen.frames(of: job, order: frames.order)
        }
        let since = frames.job == job ? frames.version : nil
        let answer = try await service.ask(FramesAsk(job: job, since: since))
        guard current == job else { return }
        // The next render has started, and its name stands above the picture now.
        if frames.job != job { playback.close() }
        frames.take(answer, of: job)
        seen.keep(frames)
    }

    /// Beside everything else, because it looks at folders on every drive, and one that doesn't answer takes a while.
    private func lookAtSpace() {
        guard spaceRead == nil else { return }
        spaceRead = Task {
            if let answer = try? await service.ask(SpaceAsk()) { space = answer }
            spaceRead = nil
        }
    }

    /// Returns what happened, for whoever can't see the list.
    func trash(_ job: JobID) async -> String? {
        var words: String?
        await tell {
            let done = try await $0.ask(TrashAsk(job: job, sender: Self.person))
            space = try await $0.ask(SpaceAsk())
            words = "\(Words.count(done.frames, "frame")) moved to the Trash"
            if done.framesKept > 0 || done.reason != nil {
                let kept =
                    done.framesKept > 0
                    ? "\(Words.count(done.framesKept, "frame")) couldn't be moved, or the files were changed after rendering"
                    : "Not everything could be moved"
                throw Problem(
                    .notPossibleNow, ([kept] + [done.reason].compactMap(\.self)).joined(separator: ". "))
            }
        }
        return words
    }
    func mark(_ frame: Int, _ isMarked: Bool) async { await mark(FrameSet([frame]), isMarked) }
    func mark(_ some: FrameSet, _ isMarked: Bool) async {
        guard let job = frames.job else { return }
        // Those that change, so that a refusal takes back no other mark.
        let changed = some.subtracting(isMarked ? frames.marked : some.subtracting(frames.marked))
        guard !changed.isEmpty else { return }
        frames.mark(changed, isMarked)
        await tell {
            do {
                _ = try await $0.ask(
                    MarkAsk(job: job, frames: changed, isMarked: isMarked, sender: Self.person))
            } catch {
                if frames.job == job { frames.mark(changed, !isMarked) }
                throw error
            }
        }
    }

    /// The last one that somebody clicked, while the answers for others are still on their way.
    @ObservationIgnored private var wantedFrame: Int?
    /// Shows one frame of a job on the Live screen, until somebody goes back to the newest one.
    func show(frame number: Int, of job: JobID) async {
        if shown?.latestFrame?.frame == number { return showNewestFrame() }
        wantedFrame = number
        // A frame may have been rendered again since the list was read. Without news, the answer is short.
        let since = seen.has(job) ? seen.frames(of: job, order: frames.order).version : nil
        guard let answer = try? await service.ask(FramesAsk(job: job, since: since)) else { return }
        var list = seen.frames(of: job, order: frames.order)
        list.take(answer, of: job)
        seen.keep(list)
        guard current == job, wantedFrame == number, let shown,
            let frame = seen.frames(of: job, order: .number).all.first(where: { $0.frame == number })
        else { return }
        (picked, pickedFound) = (job, .init(job: job, name: shown.name, frame: FramesScreen.latest(frame)))
    }

    /// Other versions of a frame of the job on the Frames screen.
    /// The form for the videos of a job, as somebody left it.
    func export(of job: JobReport) -> VideoExporting {
        if let known = exports[job.job] {
            known.refresh(job)
            return known
        }
        let new = VideoExporting(job)
        exports[job.job] = new
        return new
    }

    /// Goes to the next frame, also from the one that is playing.
    func step(by step: Int) {
        guard playback.isPlaying else { return frames.move(by: step) }
        playback.pause()
        followPlayback()
        frames.move(by: step)
        if let picked = frames.picked, playback.has(picked) { playback.show(picked) }
    }

    /// The facts beside a paused playback are those of the frame that it shows.
    func followPlayback() {
        guard playback.isReady, !playback.isPlaying, frames.picked != playback.shown else { return }
        frames.pick(playback.shown)
    }
    /// Goes to the frame that somebody picks, for example in the strip.
    func followPick() async {
        guard playback.isReady, let picked = frames.picked, picked != playback.shown else { return }
        // One that has come since then isn't in the video.
        guard playback.has(picked) else { return playback.close() }
        playback.pause()
        await playback.go(toFrame: picked)
    }

    func versions(of frame: Int) async -> [VersionsAsk.Version] {
        guard let job = frames.job else { return [] }
        return (try? await service.ask(VersionsAsk(job: job, frame: frame)).versions) ?? []
    }

    func rerender(_ some: FrameSet) async {
        guard let job = frames.job else { return }
        await change { try await $0.ask(RerenderAsk(job: job, frames: some, sender: Self.person)) }
    }

    private func lookAtRequests() async throws {
        let open = status?.requests ?? []
        guard !open.isEmpty else {
            if !requests.isEmpty { requests = [] }
            return
        }
        // What a request would change moves with the queue, but not from one second to the next.
        let isNew = open.map(\.id) != requests.map(\.id)
        guard isNew || requestsReadAt.map({ ContinuousClock.now - $0 > .seconds(5) }) ?? true else { return }
        requests = try await service.ask(RequestsAsk()).open
        requestsReadAt = .now
    }

    private func lookAt(_ job: JobID) async throws {
        // An older job is in none of the lists. Then the last answer about it is all that is known.
        let known = everyJob.first { $0.job == job } ?? (shown?.job == job ? shown : nil)
        // All frame times can be a long list, so only when there are new ones.
        let isNew = timesFor == nil || timesFor != known.map(Times.init)
        let saves = notes[job]?.saves
        do {
            let report = try await service.ask(ShowAsk(job: job, everyFrame: isNew))
            heard(report.note, on: job, after: saves)
            // Somebody may have picked another one meanwhile.
            guard current == job else { return }
            // The tests of another job have nothing to do with this one.
            if tests.job != job { tests.leave(for: job) }
            if shown != report { shown = report }
            exports[report.job]?.refresh(report)
            if isNew {
                frameTimes = (report.details?.frameTimes ?? []).sorted { $0.frame < $1.frame }
                timesFor = Times(report)
            }
            seen.keep(report, frameTimes)
            if screen == .live { await lookAtTests(of: report) }
        } catch let refusal as Problem where refusal.code == .noSuchJob {
            notes[job] = nil
            (shown, picked, writingAbout) = (nil, nil, nil)
            tests.leave(for: nil)
        }
    }

    private func lookAtTests(of job: JobReport) async {
        guard TestSeries.canHave(job) else {
            if tests.job != job.job || !tests.all.isEmpty { tests.leave(for: job.job) }
            return
        }
        let known = everyJob
        if tests.isDue(job, among: known, isSeen: viewers > 0) {
            // An older service doesn't know the question.
            let answer = try? await service.ask(SeriesAsk(job: job.job))
            guard current == job.job else { return }
            tests.take(answer?.jobs, for: job, among: known)
        }
        if let chosen = tests.chosen {
            let saves = notes[chosen]?.saves
            guard let report = try? await service.ask(ShowAsk(job: chosen)) else { return }
            tests.take(details: report)
            if tests.chosen == chosen { heard(report.note, on: chosen, after: saves) }
        }
    }

    // MARK: Changing

    /// The person at this Mac. They may change every job.
    private static let person = Sender(name: "You", isPerson: true)

    /// Test frames that show another version of the scene than the one that would render now. New ones may come from
    /// somewhere else, so it says which ones.
    private(set) var changedScenes: [JobID: [JobReport.LatestFrame]] = [:]
    /// The rest renders only from what the test frames show, unless somebody says that the changed scene is fine, too.
    func approve(_ job: JobID, evenIfChanged: Bool = false) async {
        let ask = ControlAsk(
            job: job, action: .approve, sender: Self.person, evenIfChanged: evenIfChanged ? true : nil)
        changedScenes[job] = nil
        await tell {
            do {
                let report = try await $0.ask(ask)
                if shown?.job == report.job { shown?.state = report.state }
            } catch let refusal as Problem where refusal.code == .sceneChanged {
                try await offerNewTests(of: job, $0)
            }
        }
    }
    /// The choice stands beside the test frames.
    private func offerNewTests(of job: JobID, _ service: any Answering) async throws {
        changedScenes[job] = try await service.ask(ShowAsk(job: job)).details?.testResults ?? []
        if shown?.job != job || screen != .live {
            screen = .live
            pick(job)
        }
    }
    func renderNewTests(of job: JobReport) async {
        guard let tests = job.details?.testFrames else { return }
        changedScenes[job.job] = nil
        await change {
            try await $0.ask(RerenderAsk(job: job.job, frames: tests, sender: Self.person))
        }
    }
    /// Whether the scene was saved again, as far as anybody can tell without reading all of it.
    func hasSceneChanged(_ job: JobReport) -> Bool {
        guard job.state == .needsApproval, let scene = job.details?.scene else { return false }
        let older = scene.olderFrames?.intersection(job.details?.testFrames ?? FrameSet()).isEmpty == false
        let isKnown = changedScenes[job.job].map { $0 == job.details?.testResults ?? [] } ?? false
        return isKnown || scene.changedAt != nil || older
    }

    func control(_ job: JobID, _ action: ControlAsk.Action, why: String? = nil) async {
        if action == .approve { return await approve(job) }
        await change { try await $0.ask(ControlAsk(job: job, action: action, sender: Self.person, why: why)) }
    }

    /// Asks whoever cancels a job that would lose something.
    @ObservationIgnored var confirms: @MainActor (Question) async -> Bool = Question.ask
    /// A job that stands still between frames keeps them and can be resumed, so nobody has to confirm that.
    func cancel(_ job: JobReport) async {
        // It may have started since the button was drawn.
        let now = everyJob.first { $0.job == job.job } ?? job
        if let loss = Wording.lossOfCancelling(now), await !confirms(.init(cancelling: now.name, loss)) {
            return
        }
        await control(job.job, .cancel)
    }

    /// Asks GitHub now.
    func lookForUpdates() async { await tell { updates = try await $0.ask(UpdatesAsk(looks: true)) } }
    /// Whether somebody has asked from the menu, and the answer isn't there yet.
    private(set) var isCheckingForUpdates = false
    /// Asks GitHub now and says what came out, also without a window. Returns whether somebody wants to go on in Settings.
    func checkForUpdates() async -> Bool {
        guard !isCheckingForUpdates else { return false }
        isCheckingForUpdates = true
        defer { isCheckingForUpdates = false }
        let question: Question
        do {
            let report = try await service.ask(UpdatesAsk(looks: true))
            updates = report
            let words = UpdateWords(
                report, rendering: rendering, canReopen: canReopen, isExporting: isExporting,
                setup: setup.stepWithPrograms)
            question = Question(words, problem: report.isBusy ? nil : report.problem)
        } catch let refusal as Problem {
            // The question on screen says what went wrong, so the screen behind it doesn't have to.
            question = Question(noUpdateCheck: Reading.sentence(refusal.message))
        } catch {
            question = Question(
                noUpdateCheck: isUpdating
                    ? "Version \(coming) is being installed. Check again in a moment."
                    : "The Bullpen service can't be reached.")
        }
        guard await confirms(question) else { return false }
        (screen, showsUpdates) = (.settings, true)
        return true
    }
    /// Settings scrolls to the box for updates, once.
    var showsUpdates = false
    func looksForUpdates(_ isOn: Bool) async {
        await tell {
            keep(
                try await $0.ask(
                    SettingsAsk(
                        name: "look-for-updates", value: isOn ? "on" : "off", sender: Self.person)))
            updates = try await $0.ask(UpdatesAsk())
        }
    }
    func install(update version: String) async {
        await tell { updates = try await $0.ask(UpdatesAsk(installs: version, sender: Self.person)) }
        lookNow()
    }
    func cancelUpdate() async {
        await tell { updates = try await $0.ask(UpdatesAsk(callsOff: true, sender: Self.person)) }
        lookNow()
    }

    /// Everything that hasn't ended, what renders first.
    var unfinished: [JobReport] { rendering + inLine }
    var inLine: [JobReport] { status?.line ?? [] }

    /// Saves what is filled in, or deletes a preset if there are no options.
    func save(preset name: String, _ options: JobOptions?) async {
        await tell { presets = try await $0.ask(PresetsAsk(preset: name, options: options)).presets }
    }

    /// What a folder would add. Nothing changes yet. `nil` if it can't be added, and `problem` says why.
    func look(atPlugin folder: String) async -> PluginsAsk.Answer? {
        var found: PluginsAsk.Answer?
        await tell { found = try await $0.ask(PluginsAsk(add: folder, onlyLooks: true)) }
        return found
    }

    func add(plugin folder: String, replaces: Bool, expects: PluginReport) async {
        await tell {
            plugins = try await $0.ask(
                PluginsAsk(
                    add: folder, replaces: replaces ? true : nil, expects: expects, sender: Self.person)
            ).plugins
        }
    }

    func remove(plugin name: String) async {
        await tell { plugins = try await $0.ask(PluginsAsk(remove: name, sender: Self.person)).plugins }
    }

    /// Where the job that is filled in would stand.
    func preview() async throws -> PreviewAsk.Answer {
        try await service.ask(PreviewAsk(job: try draft.ask(Self.person, path: NewRender.searchPath())))
    }

    /// Adds the job that is filled in, and shows it. If that fails, nothing that was typed is lost.
    func add() async {
        problem = nil
        do {
            var ask = try draft.ask(Self.person, path: NewRender.searchPath())
            let inputs = try await Inputs.of(
                ask.command, in: ask.directory, earlier: draft.origin?.again.inputs ?? [])
            ask.inputs = inputs.isEmpty ? nil : inputs
            let job = try await service.ask(ask)
            start(with: emptyDraft)
            await look()
            open(job.job)
        } catch { problem = NewRenderScreen.words(error) }
    }

    /// Changes one setting. A value that the service refuses changes nothing, and the reason is shown.
    func set(_ name: String, to value: String) async {
        await tell { keep(try await $0.ask(SettingsAsk(name: name, value: value, sender: Self.person))) }
    }

    private func keep(_ answer: SettingsAsk.Answer) {
        var known = answer.settings.count > 1 ? [:] : settings
        for setting in answer.settings { known[setting.name] = setting }
        if settings != known { settings = known }
    }

    func answer(_ request: Int, allows: Bool) async {
        let job = requests.first { $0.id == request }?.job
        await tell {
            do {
                _ = try await $0.ask(AnswerRequestAsk(request: request, allows: allows, sender: Self.person))
                requests.removeAll { $0.id == request }
            } catch let refusal as Problem where refusal.code == .sceneChanged && job != nil {
                try await offerNewTests(of: job!, $0)
            }
        }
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
        await tell {
            let report = try await work($0)
            if shown?.job == report.job { shown?.state = report.state }
        }
    }

    private func tell(_ work: (any Answering) async throws -> Void) async {
        do {
            try await work(service)
            problem = nil
        } catch let refusal as Problem {
            problem = refusal.message
        } catch {
            problem = "The Bullpen service can't be reached. Check the queue before you try that again."
        }
        lookNow()
    }
}
