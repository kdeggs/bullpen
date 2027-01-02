import BullpenCore
import BullpenProtocol
import Observation
import SwiftUI

/// The tests of the same thing as the job on the Live screen, and which of them somebody looks at.
@MainActor @Observable
final class TestSeries {
    /// The job they are shown with. It is usually one of them.
    private(set) var job: JobID?
    /// Newest first.
    private(set) var all: [JobReport] = []
    /// Another test than the job itself, shown in its place.
    private(set) var chosen: JobID?
    /// The one that is compared with the one on screen. It is A, and the one on screen B.
    private(set) var compared: JobID?
    /// How much of A there is, from 0 to 1.
    var wipe = 0.5
    /// The two stand side by side, because they have different proportions.
    var isApart = false
    /// The image has the window for itself.
    var isFull = false
    /// It stays when another test is chosen.
    let zoomer = Zoomer()
    /// The ones that were chosen, with their details.
    private(set) var details: [JobID: JobReport] = [:]
    private var files: [JobID: ImageFile] = [:]
    /// Their only frame was saved to the same file as that of a later one, so the file shows that one now.
    private var replaced: Set<JobID> = []
    /// Another test is on screen, and its details may not be there yet.
    @ObservationIgnored var onChoice: () -> Void = {}
    /// What the last answer was based on, and when it came.
    @ObservationIgnored private var asked: (basis: [String], at: ContinuousClock.Instant)?

    /// Whoever looks at another test, compares two, has zoomed in or has one in the full window stays with this job, also
    /// when the next one begins.
    var holds: JobID? { chosen != nil || compared != nil || isFull || !zoomer.isFit ? job : nil }

    /// A sequence has frames to look through instead.
    static func canHave(_ job: JobReport) -> Bool { job.image != nil || job.framesTotal ?? 1 <= 1 }

    // MARK: What to show

    /// The job whose picture stands in the place of this one: itself, or the chosen test.
    func current(for job: JobReport) -> JobReport {
        guard job.job == self.job, let chosen else { return job }
        return details[chosen] ?? all.first { $0.job == chosen } ?? job
    }
    /// A of the comparison, if there is one beside this job.
    func other(than job: JobReport) -> JobReport? {
        guard job.job == shown, let compared else { return nil }
        return all.first { $0.job == compared }
    }
    func file(of job: JobReport) -> ImageFile? {
        files[job.job].flatMap { $0.image == job.shownImage ? $0 : nil }
    }

    /// What to say in place of a picture that is gone for good.
    func instead(of job: JobID) -> String? {
        replaced.contains(job) ? "A later job replaced this image" : nil
    }
    private static func replaced(among tests: [JobReport]) -> Set<JobID> {
        let frames = tests.compactMap { test in
            test.shownImage == nil
                ? test.latestFrame.flatMap { frame in frame.file.map { (test.job, $0, frame.at) } } : nil
        }
        let last = Dictionary(frames.map { ($0.1, $0) }) {
            ($0.2, $0.0.number) > ($1.2, $1.0.number) ? $0 : $1
        }
        return Set(frames.filter { last[$0.1]?.0 != $0.0 }.map(\.0))
    }

    // MARK: Choosing

    func choose(_ test: JobID) {
        guard test != shown, all.contains(where: { $0.job == test }) else { return }
        if compared != nil {
            compared = test
        } else {
            chosen = test == job ? nil : test
            onChoice()
        }
    }
    /// The one on screen, if it is a test with something to see.
    var shown: JobID? { chosen ?? all.first { $0.job == job }?.job }
    /// The one that the keys move.
    var marked: JobID? { compared ?? shown }
    /// Its letter in the comparison.
    func letter(_ test: JobID) -> String? {
        compared == nil ? nil : test == compared ? "A" : test == shown ? "B" : nil
    }
    /// Goes to an older test, or with a negative number to a newer one.
    func step(by step: Int) {
        guard let place = all.firstIndex(where: { $0.job == marked }) else {
            if let first = all.first { choose(first.job) }
            return
        }
        var next = place + step
        // B can't be A as well.
        if compared != nil, all.indices.contains(next), all[next].job == shown { next += step }
        if all.indices.contains(next) { choose(all[next].job) }
    }

    // MARK: Comparing

    var canCompare: Bool { all.count > 1 && shown != nil }
    /// Starts with the test before the one on screen, or for the oldest one with the one after it.
    func compare() {
        guard canCompare, let place = all.firstIndex(where: { $0.job == shown }) else { return }
        compared = all[all.indices.contains(place + 1) ? place + 1 : place - 1].job
    }
    func stopComparing() { compared = nil }
    func swap() {
        guard let compared, let shown else { return }
        (chosen, self.compared) = (compared == job ? nil : compared, shown)
        onChoice()
    }

    // MARK: Asking

    /// Somebody went to a job, so its own image is there first.
    func leave(for job: JobID?) {
        (chosen, compared, isFull, wipe) = (nil, nil, false, 0.5)
        zoomer.reset()
        guard self.job != job else { return }
        (self.job, all, asked) = (job, [], nil)
        (files, details, replaced) = ([:], [:], [])
    }

    /// Whether there may be other tests than in the last answer.
    ///
    /// - Parameter isSeen: Older tests can be removed from the history, which shows nowhere else. Only for whoever looks.
    func isDue(_ job: JobReport, among known: [JobReport], isSeen: Bool) -> Bool {
        let basis = Self.basis(job, known)
        guard self.job == job.job, let asked, asked.basis == basis else { return true }
        return isSeen && ContinuousClock.now - asked.at > .seconds(30)
    }
    private static func basis(_ job: JobReport, _ known: [JobReport]) -> [String] {
        let same = known.filter {
            canHave($0) && $0.job != job.job
                && $0.name.localizedCaseInsensitiveCompare(job.name) == .orderedSame
        }
        return (same + [job]).map {
            "\($0.job) \($0.state.rawValue) \($0.image?.copyFile ?? "") \($0.latestFrame.map { "\($0.at)" } ?? "") \($0.note ?? "")"
        }
    }

    /// - Parameter answer: `nil` if there was none, such as from an older service.
    func take(_ answer: [JobReport]?, for job: JobReport, among known: [JobReport]) {
        if self.job != job.job { leave(for: job.job) }
        asked = (Self.basis(job, known), .now)
        guard let answer, answer != all else { return }
        (all, replaced) = (answer, Self.replaced(among: answer))
        if let chosen, !all.contains(where: { $0.job == chosen }) { self.chosen = nil }
        if compared != nil, shown == nil || compared == shown || !all.contains(where: { $0.job == compared })
        {
            stopComparing()
        }
    }
    func take(details report: JobReport) {
        if report.job == chosen, details[report.job] != report { details[report.job] = report }
    }

    /// Finds out which file shows the image of each, and again every few seconds, because a script can save over one at any
    /// time.
    func follow(_ jobs: [JobReport]) async {
        while !Task.isCancelled {
            for job in jobs {
                guard let image = job.shownImage else { continue }
                let new = await Pictures.shared.file(of: image, look: job.look, before: files[job.job])
                guard !Task.isCancelled else { return }
                if files[job.job] != new { files[job.job] = new }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }
}

/// What there is to see of a job that can have an image, or of two of them, in a place that is as large for every test.
struct TestStage: View {
    let job: JobReport
    let queue: Queue
    private var tests: TestSeries { queue.tests }

    var body: some View {
        let other = tests.other(than: job)
        ZStack {
            if let other {
                Color.hex(0x101111)
                CompareView(
                    one: side(other), other: side(job), wipe: Bindable(tests).wipe,
                    isApart: Bindable(tests).isApart, zoomer: tests.zoomer
                )
                .help("Hold F to see only A")
            } else if let image = job.shownImage {
                ImageView(
                    job: job, image: image, file: tests.file(of: job), zoomer: tests.zoomer,
                    isOther: tests.chosen == job.job)
            } else {
                NoImage(job: job)
            }
        }
        .task(id: [job.shownImage, other?.shownImage]) {
            await tests.follow([job, other].compactMap(\.self))
        }
    }

    private func side(_ job: JobReport) -> CompareView.Side {
        var side = CompareView.Side(title: "Job \(job.job)", instead: tests.instead(of: job.job))
        guard side.instead == nil else { return side }
        side.standIn = TestThumbnail.key(of: job)
        if job.shownImage != nil {
            let file = tests.file(of: job)
            (side.key, side.isOriginal) = (file?.key, file?.isOriginal ?? false)
        } else {
            side.key = job.latestFrame.flatMap { Pictures.only($0, of: job, side: ImageFile.side) }
        }
        return side
    }
}

/// What somebody can do with the image of a job, or with the only frame of one.
struct StageButtons: View {
    let tests: TestSeries

    var body: some View {
        ZoomChoice(zoomer: tests.zoomer)
        if tests.isFull {
            Button("Exit full window") { tests.isFull = false }.buttonStyle(PlainButton())
                .keyboardShortcut(.cancelAction)
        } else {
            Button("Full window") { tests.isFull = true }.buttonStyle(PlainButton())
        }
        if tests.compared != nil {
            Button("Stop comparing") { tests.stopComparing() }.buttonStyle(PlainButton())
        } else if tests.canCompare {
            Button("Compare") { tests.compare() }.buttonStyle(PlainButton())
                .help("Compares this image with an earlier test")
        }
    }
}

/// For the comparison of two tests.
struct CompareControls: View {
    @Bindable var tests: TestSeries
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Button("Swap A and B") { tests.swap() }.buttonStyle(PlainButton())
            if !tests.isApart {
                Text("Wipe").accessibilityHidden(true)
                SmallSlider(
                    title: "Wipe", value: $tests.wipe, range: 0...1, spoken: CompareView.spoken(tests.wipe)
                )
                .frame(width: 180)
            }
        }
    }
}

/// One image or the comparison, with the window for itself. Escape goes back.
struct FullWindow: View {
    let job: JobReport
    let queue: Queue
    @AppStorage("overlay") private var overlay = Overlay.basic
    @AppStorage("grid") private var hasGrid = false
    @Environment(\.palette) private var palette

    var body: some View {
        let tests = queue.tests
        let current = tests.current(for: job)
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(job.name).font(.title).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if tests.compared != nil { CompareControls(tests: tests).padding(.trailing, 10) }
                StageButtons(tests: tests)
            }
            Group {
                if tests.compared == nil, current.shownImage == nil, current.latestFrame != nil {
                    FrameView(
                        job: current, overlay: overlay, hasGrid: hasGrid, zoomer: tests.zoomer,
                        fillsPlace: true, instead: tests.instead(of: current.job))
                } else {
                    TestStage(job: current, queue: queue)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(palette.stage)
    }
}

/// The tests with the same name side by side. The arrow keys go through them, so together they are one stop for the Tab key.
struct TestRow: View {
    let name: String
    let tests: TestSeries
    @State private var place = ScrollPosition(idType: JobID.self)
    @FocusState private var hasKeys: Bool
    @Environment(\.palette) private var palette

    /// The service answers with this many at most.
    static let most = 200
    static func count(_ count: Int) -> String {
        count < most ? "\(Words.count(count, "test")), newest first" : "The newest \(most) tests"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Tests named “\(name)”").font(.strong).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if tests.compared != nil {
                    CompareControls(tests: tests).fixedSize()
                } else {
                    Text(Self.count(tests.all.count)).foregroundStyle(palette.quietOnStage).fixedSize()
                }
            }
            .frame(minHeight: 32)
            row
        }
    }

    private var row: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(tests.all, id: \.job) { test in
                    TestThumbnail(
                        test: test, letter: tests.letter(test.job), outline: outline(test.job),
                        instead: tests.instead(of: test.job)
                    ) {
                        tests.choose(test.job)
                        hasKeys = true
                    }
                }
            }
            .scrollTargetLayout()
            .padding(4)
        }
        .scrollPosition($place)
        .frame(height: TestThumbnail.height + 8)
        .padding(.horizontal, -4)
        .background { if hasKeys { ComesIntoView() } }
        .focusable().focused($hasKeys)
        .onMoveCommand { direction in
            switch direction {
            case .left: tests.step(by: -1)
            case .right: tests.step(by: 1)
            default: break
            }
        }
        .onChange(of: tests.marked, initial: true) {
            if let marked = tests.marked { place.scrollTo(id: marked) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tests named \(name)")
    }

    /// The one that the keys move has the color of the keyboard while they are here.
    private func outline(_ test: JobID) -> Color? {
        if hasKeys, test == tests.marked ?? tests.all.first?.job { return palette.focus }
        return test == tests.shown || test == tests.compared ? palette.text : nil
    }
}

/// A test in the row: its picture, its number, when it was, and its note.
struct TestThumbnail: View {
    static let width: CGFloat = 164
    static let height: CGFloat = width * 9 / 16 + 64
    static let side = 400
    let test: JobReport
    /// A or B, if it is one of two that are compared.
    var letter: String?
    /// Around the one that is shown.
    let outline: Color?
    /// Why there is no picture.
    var instead: String?
    let choose: () -> Void
    @State private var picture: Pictures.Picture?
    /// It can't be read.
    @State private var isGone = false
    @Environment(\.palette) private var palette

    /// The small copy shows what the script saved, also after the file has changed.
    static func key(of image: JobImage) -> Pictures.Key { ImageFile.small(image, side: side) }
    static func key(of test: JobReport) -> Pictures.Key? {
        if let image = test.shownImage { return key(of: image) }
        return test.latestFrame.flatMap { Pictures.only($0, of: test, side: side) }
    }
    private var key: Pictures.Key? { instead == nil ? Self.key(of: test) : nil }
    private var shown: Pictures.Picture? { picture ?? key.flatMap(Pictures.shared.known) }
    private var at: Date { test.image?.at ?? test.latestFrame?.at ?? test.addedAt }

    static func words(_ test: JobReport, at: Date, letter: String? = nil, instead: String? = nil) -> String {
        [letter, "Job \(test.job)", instead, Reading.day(at), test.note].compactMap(\.self).joined(
            separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.hex(0x101111)
                SmallPicture(
                    picture: shown, isGone: isGone, fills: false,
                    why: instead == nil ? "Can't open" : "Replaced")
            }
            .frame(width: Self.width, height: Self.width * 9 / 16).clipped()
            .overlay(alignment: .topLeading) {
                if let letter { Text(letter).font(.text(12, .semibold)).onPicture().padding(6) }
            }
            .overlay {
                if let outline { Rectangle().strokeBorder(outline, lineWidth: 2).padding(-4) }
            }
            .padding(.bottom, 7)
            HStack(alignment: .firstTextBaseline) {
                Text("Job \(test.job)").font(.strong)
                Spacer(minLength: 8)
                Text(Wording.when(at)).foregroundStyle(palette.quietOnStage)
            }
            .lineLimit(1)
            Text(test.note ?? "").font(.small).foregroundStyle(palette.quietOnStage).lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .frame(width: Self.width, height: Self.height, alignment: .top)
        .contentShape(.rect)
        .onTapGesture(perform: choose)
        .help(instead ?? test.note ?? "Job \(test.job)")
        .task(id: key) {
            guard let key else {
                (picture, isGone) = (nil, true)
                return
            }
            let new = await Pictures.shared.picture(key)
            guard !Task.isCancelled else { return }
            (picture, isGone) = (new ?? picture, new == nil)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Self.words(
                test, at: at, letter: letter, instead: instead ?? SmallPicture.instead(shown, isGone: isGone))
        )
        .accessibilityAddTraits(outline == nil ? .isButton : [.isButton, .isSelected])
        .accessibilityAction(.default, choose)
    }
}
