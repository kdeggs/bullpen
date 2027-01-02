import AppKit
import BullpenCore
import BullpenProtocol
import SwiftUI

/// Every finished frame of a job: to look through, to check, and to render again.
struct FramesScreen: View {
    let queue: Queue
    @AppStorage("overlay") private var overlay = Overlay.basic
    @AppStorage("grid") private var hasGrid = false
    @State private var isFull = false
    @AppStorage("contactSheet") private var isSheet = false
    /// The job whose videos somebody makes. It stays the same if another one starts meanwhile.
    @State private var exporting: VideoExporting?
    /// For the frames of this job, as it was chosen last.
    @State private var audio = ""
    /// What the frame on screen can be compared with, and what somebody chose of that.
    /// `nil` until they are known.
    @State private var versions: [VersionsAsk.Version]?
    @State private var comparison: Comparison?
    @State private var wipe = 0.5
    @State private var stripPlace = ScrollPosition(idType: Int.self)
    /// The middle of what is shown at 100%, as a part of the picture.
    @State private var spot = UnitPoint.center
    @State private var steps = FullFrame.Steps()
    @FocusState private var isFocused: Bool
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    private var list: FrameList { queue.frames }

    static func rendered(_ job: JobReport) -> String? {
        guard let total = job.framesTotal else { return nil }
        return "\(job.framesDone ?? 0) of \(Words.count(total, "frame")) rendered"
    }

    var body: some View {
        if let exporting {
            ExportScreen(export: exporting) { self.exporting = nil }.modifier(Typing(queue: queue))
        } else if let job = queue.shown, list.job != job.job, job.framesTotal != nil || job.latestFrame != nil
        {
            // Nothing of another job may stand under this name.
            FramesLoading(isSheet: isSheet) {
                AppIcon(path: AppIcon.path(of: job.program), size: 22)
                WhichJob(queue: queue)
            }
        } else if let job = queue.shown, list.job == job.job, job.framesTotal != nil || !list.all.isEmpty {
            if isSheet {
                VStack(alignment: .leading, spacing: 10) {
                    head(job)
                    if let problem = queue.problem { Notice(text: problem) { queue.problem = nil } }
                    ContactSheet(queue: queue, rendered: Self.rendered(job)) { isSheet = false }
                    HStack { marked(job) }
                }
                .padding(.horizontal, 16).padding(.vertical, 12).background(palette.stage)
            } else {
                HStack(spacing: 0) {
                    stage(job).frame(maxWidth: .infinity, maxHeight: .infinity)
                    palette.line.frame(width: 1)
                    if queue.playback.isPlaying {
                        // The facts are about one frame, and now there is another one at every moment.
                        Text("Pause to inspect a frame").foregroundStyle(palette.quiet)
                            .frame(width: 290).frame(maxHeight: .infinity)
                    } else {
                        FrameFacts(job: job, queue: queue, spot: $spot).frame(width: 290)
                    }
                }
            }
        } else {
            VStack(spacing: 10) {
                Text(queue.shown == nil ? "No render yet" : "This job has no individual frames").font(.title)
                Text("Once a job renders an image sequence, its finished frames show up here.")
                    .foregroundStyle(
                        palette.quiet)
                WhichJob(queue: queue)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { Stripes() }
        }
    }

    private func stage(_ job: JobReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            head(job)
            if let problem = queue.problem { Notice(text: problem) { queue.problem = nil } }
            Group {
                if queue.playback.isOpen {
                    PlayerView(player: queue.playback.player)
                        .accessibilityLabel("Frame \(queue.playback.frame) of \(job.name)")
                } else if let frame = list.current, let file = frame.file, let comparison,
                    let version = comparison.version(in: versions ?? [])
                {
                    CompareView(
                        one: (
                            .init(path: version.file, at: version.at, side: 2400, look: version.look),
                            Self.title(version)
                        ),
                        other: (
                            .init(path: file, at: frame.at, side: 2400, look: frame.look ?? job.look),
                            "Current version, \(Reading.day(frame.at))"
                        ), wipe: $wipe)
                } else if comparison != nil, let frame = list.current {
                    Text(
                        versions == nil
                            ? "Looking for other versions"
                            : "Frame \(frame.frame) has no other version to compare with"
                    )
                    .foregroundStyle(palette.quietOnStage)
                } else if isFull, let file = list.current?.file {
                    FullFrame(
                        frame: list.current!.frame, path: file, at: list.current!.at,
                        look: list.current!.look ?? job.look, spot: $spot,
                        steps: steps)
                } else {
                    FrameView(
                        job: job, chosen: list.current.map(Self.latest), overlay: overlay, hasGrid: hasGrid
                    )
                    .overlay {
                        GeometryReader { place in
                            Color.clear.contentShape(.rect).onTapGesture { point in
                                spot = UnitPoint(
                                    x: point.x / place.size.width, y: point.y / place.size.height)
                            }
                        }
                    }
                    .help("Click a place to see it at 100% on the right")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if queue.playback.isOpen || queue.playback.problem != nil {
                if let problem = queue.playback.problem { Text(problem).foregroundStyle(palette.amber) }
                PlaybackBar(
                    playback: queue.playback, start: list.start(of: job), fps: job.details?.scene?.fps,
                    audio: $audio,
                    toggle: { play(job) },
                    close: stopPlaying)
            } else {
                controls(job)
            }
            strip
            track(job)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(palette.stage)
        .focusable().focused($isFocused)
        .onMoveCommand { direction in
            switch direction {
            case .left: queue.step(by: -1)
            case .right: queue.step(by: 1)
            default: break
            }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) {
            press in
            guard press.modifiers.contains(.shift) else { return .ignored }
            guard isFull else {
                guard !queue.playback.isOpen, press.key == .leftArrow || press.key == .rightArrow else {
                    return .ignored
                }
                queue.frames.extend(by: press.key == .leftArrow ? -1 : 1)
                return .handled
            }
            switch press.key {
            case .leftArrow: steps.x -= 1
            case .rightArrow: steps.x += 1
            case .upArrow: steps.y -= 1
            default: steps.y += 1
            }
            return .handled
        }
        .onKeyPress(.space) {
            play(job)
            return .handled
        }
        .onChange(of: job.job, initial: true) { audio = VideoExporting.audio(for: job.folder ?? "") }
        .onChange(of: audio) {
            VideoExporting.keep(audio, for: job.folder ?? "")
            // With another sound it is another video.
            if queue.playback.isOpen { queue.playback.close() }
        }
        .onChange(of: queue.playback.isPlaying ? nil : queue.playback.place) { queue.followPlayback() }
        .onChange(of: list.picked) { Task { await queue.followPick() } }
        // The contact sheet has no picture that could play.
        .onDisappear { queue.playback.close() }
        // Rendered again, it has one version more.
        .task(id: list.current.map { "\($0.frame) \($0.at)" }) {
            versions = nil
            // Not for every frame that somebody only passes.
            guard let frame = list.current?.frame, (try? await Task.sleep(for: .milliseconds(120))) != nil
            else {
                return
            }
            let found = await queue.versions(of: frame)
            if !Task.isCancelled { versions = found }
        }
        .onAppear { isFocused = true }
        // After the search field, the keys are for the frames again.
        .onChange(of: queue.leftSearch) { isFocused = true }
    }

    private func play(_ job: JobReport) {
        let playback = queue.playback
        if playback.isPlaying {
            playback.pause()
            queue.followPlayback()
        } else if playback.prepared == nil {
            (comparison, isFull) = (nil, false)
            playback.play(
                list.all, fps: job.details?.scene?.fps ?? 24, look: job.look, audio: audio,
                version: list.version ?? "", from: list.picked == list.all.last?.frame ? nil : list.picked)
        }
    }
    private func stopPlaying() {
        queue.playback.pause()
        queue.followPlayback()
        queue.playback.close()
        isFocused = true
    }

    static func title(_ version: VersionsAsk.Version) -> String {
        version.job == nil && version.name == nil
            ? "Replaced \(Reading.day(version.at))"
            : [
                version.name, version.job.map { "job \($0)" },
                version.at == .distantPast ? nil : Reading.day(version.at),
            ].compactMap(\.self)
                .joined(separator: ", ")
    }

    static func latest(_ frame: FramesAsk.Frame) -> JobReport.LatestFrame {
        .init(frame: frame.frame, file: frame.file, seconds: frame.seconds, at: frame.at, look: frame.look)
    }

    // MARK: Above the picture

    private func head(_ job: JobReport) -> some View {
        HStack(spacing: 8) {
            AppIcon(path: AppIcon.path(of: job.program), size: 22)
            WhichJob(queue: queue)
            if job.state == .paused || job.state == .held {
                Button("Resume") { Task { await queue.control(job.job, .resume) } }.buttonStyle(PlainButton())
                    .accessibilityLabel("Resume \(job.name)")
            }
            Spacer(minLength: 12)
            ForEach(FrameList.Filter.allCases, id: \.self) { filter in
                let count = list.count(filter)
                if filter == .all || count > 0 || list.filter == filter {
                    Button("\(filter.title) \(count)") { queue.frames.filter = filter }
                        .buttonStyle(PlainButton(isOn: list.filter == filter))
                        .accessibilityAddTraits(list.filter == filter ? .isSelected : [])
                }
            }
            HStack(spacing: 4) {
                Spacer().frame(width: 10)
                ForEach([false, true], id: \.self) { sheet in
                    Button(sheet ? "Contact sheet" : "Single frame") { isSheet = sheet }
                        .buttonStyle(PlainButton(isOn: isSheet == sheet))
                        .accessibilityAddTraits(isSheet == sheet ? .isSelected : [])
                }
            }
            Choice(
                title: "Frame sort order", shown: list.order.title,
                options: FrameList.Order.allCases.map { ($0.rawValue, $0.title) }
            ) { queue.frames.order = FrameList.Order(rawValue: $0) ?? .number }
        }
        .lineLimit(1)
    }

    // MARK: Below it

    private func controls(_ job: JobReport) -> some View {
        HStack(spacing: 8) {
            if !list.selected.isEmpty {
                let isMarked = list.selected.subtracting(list.marked).isEmpty
                Button("\(isMarked ? "Unmark" : "Mark") \(list.selected.count) frames") {
                    // Looked up now, because a shortcut can keep what the button said for earlier frames.
                    let now = queue.frames
                    guard !now.selected.isEmpty else { return }
                    Task { await queue.mark(now.selected, !now.selected.subtracting(now.marked).isEmpty) }
                }
                .buttonStyle(PlainButton(isOn: true)).keyboardShortcut("m", modifiers: [])
            } else if let frame = list.current {
                Button(frame.isMarked == true ? "Unmark frame" : "Mark for re-render") {
                    // Looked up now, because a shortcut can keep what the button said for an earlier frame.
                    guard let now = queue.frames.current else { return }
                    Task { await queue.mark(now.frame, now.isMarked != true) }
                }
                .buttonStyle(PlainButton()).keyboardShortcut("m", modifiers: [])
            }
            Button("Composition grid") { hasGrid.toggle() }.buttonStyle(PlainButton(isOn: hasGrid)).disabled(
                isFull)
            if comparison != nil {
                Button("Close comparison") { comparison = nil }.buttonStyle(PlainButton(isOn: true))
                Text("A/B wipe").foregroundStyle(palette.quietOnStage).accessibilityHidden(true)
                SmallSlider(title: "A/B wipe", value: $wipe, range: 0...1).frame(maxWidth: 220)
            } else {
                Menu("Compare") {
                    ForEach(Comparison.choices(versions ?? []), id: \.comparison) { choice in
                        Button(choice.title) { (comparison, isFull) = (choice.comparison, false) }
                    }
                    Divider()
                    Button("Choose image") {
                        if let file = Self.choosePicture() { (comparison, isFull) = (.file(file), false) }
                    }
                }
                .menuStyle(.button).buttonStyle(PlainLook()).fixedSize()
                .modifier(FocusRing(radius: 8, outset: 3))
            }
            Button("100%") { isFull.toggle() }.buttonStyle(PlainButton(isOn: isFull))
                .help(
                    "One pixel in the file is one pixel on your screen. Drag to move around, or hold Shift and use the arrow keys"
                )
            Button("Play") { play(job) }.buttonStyle(PlainButton()).disabled(list.all.count < 2)
                .help("Plays the whole sequence, no matter which filter is on. Press Space to play or pause")
            Button("Export video") {
                queue.playback.close()
                exporting = queue.export(of: job)
            }
            .buttonStyle(PlainButton()).disabled(list.all.isEmpty)
            marked(job)
        }
    }

    @ViewBuilder private func marked(_ job: JobReport) -> some View {
        Spacer()
        if let again = job.details?.framesAgain {
            Text("\(Words.count(again.count, "frame")) will be re-rendered").foregroundStyle(
                palette.quietOnStage)
        }
        let marked = list.marked
        if !marked.isEmpty {
            Button("Re-render marked (\(marked.count))") { Task { await queue.rerender(marked) } }
                .buttonStyle(PlainButton(isOn: true))
        }
    }

    private static func choosePicture() -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose an image to compare with this frame"
        return panel.runModal() == .OK ? panel.url?.path(percentEncoded: false) : nil
    }

    var strip: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 6) {
                ForEach(list.shown) { frame in
                    StripFrame(
                        frame: frame, look: queue.shown?.look,
                        isPicked: frame.frame == list.picked || list.selected.contains(frame.frame),
                        hasKeys: isFocused
                    ) {
                        let keys = NSEvent.modifierFlags
                        if keys.contains(.command) {
                            queue.frames.toggle(frame.frame)
                        } else if keys.contains(.shift) {
                            queue.frames.extend(to: frame.frame)
                        } else {
                            queue.frames.pick(frame.frame)
                        }
                        isFocused = true
                    }
                    .help("Hold Command or Shift to select several")
                    .accessibilityAction(
                        named: list.selected.contains(frame.frame)
                            ? "Take out of selection" : "Add to selection"
                    ) { queue.frames.toggle(frame.frame) }
                }
            }
            .scrollTargetLayout()
            .padding(2)
            // Frames of another job have the same numbers, and other pictures.
            .id(list.job)
        }
        .scrollPosition($stripPlace, anchor: .center)
        .frame(height: 76)
        // Again when the list is another one, because the frame then stands somewhere else.
        .onChange(of: [list.picked, list.shown.count, list.shown.first?.frame], initial: true) {
            if let picked = list.picked, list.shown.contains(where: { $0.frame == picked }) {
                stripPlace.scrollTo(id: picked, anchor: .center)
            } else {
                // With fewer frames than before, the place where it stood may be past the last one.
                stripPlace.scrollTo(edge: .leading)
            }
        }
        .overlay {
            if list.shown.isEmpty {
                Text(list.all.isEmpty ? Wording.noFrames(queue.shown) : "No frames match this filter")
                    .foregroundStyle(
                        palette.quietOnStage)
            }
        }
        .onChange(of: list.end) { if let end = list.end { stripPlace.scrollTo(id: end) } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Frames")
    }

    /// Where frames stand on a line for all frames of a job. A job of every tenth frame has no gaps between them.
    struct Line {
        let all: FrameSet
        /// How many frames come before each range.
        private let before: [Int]
        init(_ all: FrameSet) {
            self.all = all
            before = all.ranges.reduce(into: [0]) { $0.append($0.last! + $1.count) }
        }
        private var steps: Double { Double(max(1, before.last! - 1)) }
        private func rank(_ frame: Int) -> Int {
            let index = all.ranges.firstIndex { $0.upperBound >= frame } ?? all.ranges.count
            guard index < all.ranges.count else { return max(0, before.last! - 1) }
            return before[index] + max(0, frame - all.ranges[index].lowerBound)
        }
        func place(_ frame: Int) -> Double { Double(rank(frame)) / steps }
        /// Each is as wide as one frame.
        func parts(_ frames: FrameSet) -> [ClosedRange<Double>] {
            frames.intersection(all).ranges.map { range in
                let (start, end) = (
                    Double(rank(range.lowerBound)) - 0.5, Double(rank(range.upperBound)) + 0.5
                )
                return min(1, max(0, start / steps))...min(1, max(0, end / steps))
            }
        }
        /// The frame at a part of the line.
        func frame(at part: Double) -> Int? {
            let wanted = Int((min(1, max(0, part)) * steps).rounded())
            guard let index = before.lastIndex(where: { $0 <= wanted }), index < all.ranges.count else {
                return all.last
            }
            return all.ranges[index].lowerBound + wanted - before[index]
        }
    }

    private func track(_ job: JobReport) -> some View {
        let frames = job.details?.frames ?? FrameSet(list.all.map(\.frame))
        let (first, last) = (frames.first ?? 0, frames.last ?? 0)
        let line = Line(frames)
        return VStack(spacing: 2) {
            Seam(
                part: nil, hasBall: false,
                done: line.parts(FrameSet(list.all.map(\.frame)))
            )
            .overlay {
                Canvas { context, size in
                    for frame in list.marked.frames {
                        // Wider than the white bar, which may stand on it.
                        let width = frame == list.picked ? 8.0 : 3
                        let bar = CGRect(
                            x: line.place(frame) * size.width - width / 2, y: 0, width: width, height: 24)
                        context.fill(Path(bar), with: .color(palette.amber))
                    }
                }
                GeometryReader { room in
                    if let picked = list.picked {
                        palette.text.frame(width: 2, height: 26).position(
                            x: line.place(picked) * room.size.width, y: 12)
                    }
                    Color.clear.contentShape(.rect).gesture(
                        DragGesture(minimumDistance: 0).onChanged { drag in
                            guard let wanted = line.frame(at: drag.location.x / max(1, room.size.width))
                            else { return }
                            let near = list.all.min { abs($0.frame - wanted) < abs($1.frame - wanted) }
                            if let near { queue.frames.pick(near.frame) }
                        })
                }
            }
            HStack {
                Text("\(first)")
                Spacer()
                Text(
                    "\(scheme == .dark ? "White" : "Black"): this frame. Amber: marked for re-render. Gray: not rendered yet. Red dot: flagged or slow"
                )
                Spacer()
                Text("\(last)")
            }
            .font(.small).foregroundStyle(palette.quietOnStage)
        }
        .accessibilityHidden(true)
    }
}

/// The name of the job, to choose another one.
struct WhichJob: View {
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        Menu {
            ForEach(queue.unfinished + (queue.status?.ended ?? []), id: \.job) { job in
                Button("\(job.name), \(Reading.state(job))") { queue.pick(job.job) }
            }
            Divider()
            Button("Older Jobs in History") { queue.screen = .history }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Text(queue.shown?.name ?? "Choose a job").font(.title)
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                }
                if let job = queue.shown {
                    HStack(spacing: 6) {
                        let isStill = job.state == .paused || job.state == .held
                        if isStill { Image(systemName: "pause.fill").font(.system(size: 9)) }
                        Text(Self.state(job)).font(.small)
                    }
                    .foregroundStyle(
                        job.state == .paused || job.state == .held ? palette.amber : palette.quietOnStage)
                }
            }
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
        .modifier(FocusRing(radius: 4, outset: 2))
        .accessibilityLabel("Job")
        .accessibilityValue(queue.shown.map { "\($0.name), \(Self.state($0))" } ?? "None")
    }

    static func state(_ job: JobReport) -> String {
        let words = Reading.upper(Reading.state(job))
        return [words, Reading.frames(job)].compactMap(\.self).joined(separator: ", ")
    }
}

/// A small frame: the picture, a placeholder while it loads, or a sign that it can't be read. A black one is none of those.
struct SmallPicture: View {
    let picture: Pictures.Picture?
    let isGone: Bool
    let fills: Bool
    @Environment(\.palette) private var palette

    /// The same for somebody who can't see it.
    static func instead(_ picture: Pictures.Picture?, isGone: Bool) -> String? {
        picture != nil ? nil : isGone ? "can't be opened" : "loading"
    }

    var body: some View {
        ZStack {
            if let picture {
                Image(decorative: picture.image, scale: 1).resizable()
                    .aspectRatio(contentMode: fills ? .fill : .fit).transition(.opacity)
            } else if isGone {
                VStack(spacing: 3) {
                    Image(systemName: "eye.slash")
                    Text("Can't open").font(.text(11)).lineLimit(1).minimumScaleFactor(0.8)
                }
                .foregroundStyle(Color.hex(0xc9cecb)).padding(2)
            } else {
                AfterAMoment { Skeleton(height: nil, radius: 0, isOnBlack: true) }
            }
        }
        .animation(.easeOut(duration: 0.18), value: picture != nil)
    }
}

struct StripFrame: View {
    static let side = 160
    let frame: FramesAsk.Frame
    let look: String?
    let isPicked: Bool
    /// Whether the arrow keys go from frame to frame.
    let hasKeys: Bool
    let pick: () -> Void
    @State private var picture: Pictures.Picture?
    /// It can't be read.
    @State private var isGone = false
    @Environment(\.palette) private var palette

    private var key: Pictures.Key? {
        frame.file.map { .init(path: $0, at: frame.at, side: Self.side, look: frame.look ?? look) }
    }
    private var words: String { Self.words(frame, instead: SmallPicture.instead(shown, isGone: isGone)) }
    private var shown: Pictures.Picture? { picture ?? key.flatMap(Pictures.shared.known) }
    /// - Parameter instead: What stands in place of its picture.
    static func words(_ frame: FramesAsk.Frame, instead: String? = nil) -> String {
        ([
            "Frame \(frame.frame)", instead,
            frame.seconds.map { "rendered in \(Words.clock($0))" },
            frame.isMarked == true ? "marked" : nil, frame.isAgain == true ? "rendered again" : nil,
        ].compactMap(\.self) + (frame.flags ?? []).map(\.title)).joined(separator: ", ")
    }

    var body: some View {
        Button(action: pick) {
            VStack(spacing: 3) {
                ZStack {
                    Color.hex(0x101111)
                    SmallPicture(picture: shown, isGone: isGone, fills: true)
                }
                .frame(width: 92, height: 52).clipped()
                .overlay(alignment: .topTrailing) {
                    if frame.flags?.isEmpty == false { Light(kind: .flagged).padding(4) }
                }
                .overlay(alignment: .bottom) {
                    if frame.isMarked == true { palette.amber.frame(height: 5) }
                }
                .overlay {
                    if isPicked { Rectangle().stroke(palette.text.opacity(hasKeys ? 1 : 0.5), lineWidth: 2) }
                }
                HStack {
                    Text("\(frame.frame)")
                    Spacer(minLength: 0)
                    Text(frame.seconds.map { Words.clock($0) } ?? "")
                }
                .font(.small)
            }
            .frame(width: 92)
            .contentShape(.rect)
        }
        .buttonStyle(BareButton())
        .task(id: key) {
            guard let key else {
                isGone = true
                return
            }
            let new = await Pictures.shared.picture(key)
            guard !Task.isCancelled else { return }
            (picture, isGone) = (new ?? picture, new == nil)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words)
        .accessibilityAddTraits(isPicked ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, pick)
    }
}

// MARK: - 100%

/// The whole picture with one pixel of the file on one pixel of the screen.
struct FullFrame: View {
    let frame: Int
    let path: String
    let at: Date
    var look: String?
    @Binding var spot: UnitPoint
    /// How far somebody has gone with the keys.
    struct Steps: Equatable { var (x, y) = (0, 0) }
    var steps = Steps()
    @State private var image: CGImage?
    @State private var isGone = false
    @State private var began: UnitPoint?
    @Environment(\.displayScale) private var scale

    var body: some View {
        GeometryReader { place in
            let size = CGSize(width: place.size.width * scale, height: place.size.height * scale)
            spoken(movable(size), size)
        }
        .clipped()
        .task(id: "\(path)\(at)\(look ?? "")") {
            // The picture before belongs to another frame.
            (image, isGone) = (nil, false)
            // Whoever goes through many frames quickly wants to see the last one, and not wait for all the others.
            guard (try? await Task.sleep(for: .milliseconds(60))) != nil else { return }
            let new = await Pictures.shared.full(path, at, look: look)
            guard !Task.isCancelled else { return }
            (image, isGone) = (new, new == nil)
        }
    }

    private func movable(_ size: CGSize) -> some View {
        let gesture = DragGesture().onChanged { drag(by: $0.translation, size) }.onEnded { _ in began = nil }
        return picture(size).contentShape(.rect).gesture(gesture)
            .onChange(of: steps) { old, new in
                let (x, y): (Double, Double) = (Double(new.x - old.x), Double(new.y - old.y))
                move(x, y, size)
            }
    }

    /// For whoever can't drag.
    private func spoken(_ view: some View, _ size: CGSize) -> some View {
        view.accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(
                isGone
                    ? "Can't open frame \(frame)"
                    : image == nil ? "Frame \(frame) is loading" : "Frame \(frame) at 100%"
            )
            .accessibilityAction(named: "Move left") { move(-1, 0, size) }
            .accessibilityAction(named: "Move right") { move(1, 0, size) }
            .accessibilityAction(named: "Move up") { move(0, -1, size) }
            .accessibilityAction(named: "Move down") { move(0, 1, size) }
    }

    /// - Parameter size: In pixels of the screen, as everywhere here.
    @ViewBuilder private func picture(_ size: CGSize) -> some View {
        ZStack {
            Color.hex(0x101111)
            if let image {
                Pixels(image: image, spot: spot, size: size, scale: scale)
            } else if isGone {
                Text("Can't open this image").foregroundStyle(Color.hex(0xc9cecb))
            }
        }
    }

    struct Pixels: View {
        let image: CGImage
        let spot: UnitPoint
        let size: CGSize
        let scale: Double
        var body: some View {
            if let cut = image.cropping(to: FullFrame.part(of: image, around: spot, size.width, size.height))
            {
                Image(decorative: cut, scale: scale).interpolation(.none)
            }
        }
    }

    private func drag(by way: CGSize, _ size: CGSize) {
        guard let image else { return }
        let start = began ?? Self.within(spot, image, size)
        began = start
        let next = UnitPoint(
            x: start.x - way.width * scale / Double(image.width),
            y: start.y - way.height * scale / Double(image.height))
        spot = Self.within(next, image, size)
    }

    /// A quarter of what is visible with each step.
    private func move(_ x: Double, _ y: Double, _ size: CGSize) {
        guard let image else { return }
        let start = Self.within(spot, image, size)
        let next = UnitPoint(
            x: start.x + x * size.width / 4 / Double(image.width),
            y: start.y + y * size.height / 4 / Double(image.height))
        spot = Self.within(next, image, size)
    }

    /// The nearest place that can stand in the middle. From one beyond, the first steps back would show nothing new.
    static func within(_ spot: UnitPoint, _ image: CGImage, _ size: CGSize) -> UnitPoint {
        func limit(_ value: Double, _ whole: Int, _ part: Double) -> Double {
            let half = min(0.5, part / 2 / Double(whole))
            return min(1 - half, max(half, value))
        }
        return UnitPoint(
            x: limit(spot.x, image.width, size.width), y: limit(spot.y, image.height, size.height))
    }

    /// Whole pixels around a spot, never past an edge.
    static func part(of image: CGImage, around spot: UnitPoint, _ width: Double, _ height: Double) -> CGRect {
        let size = (
            min(Double(image.width), width.rounded(.down)), min(Double(image.height), height.rounded(.down))
        )
        func start(_ middle: Double, _ whole: Int, _ part: Double) -> Double {
            min(Double(whole) - part, max(0, (middle * Double(whole) - part / 2).rounded()))
        }
        return CGRect(
            x: start(spot.x, image.width, size.0), y: start(spot.y, image.height, size.1), width: size.0,
            height: size.1)
    }
}

// MARK: - What is known about it

struct FrameFacts: View {
    let job: JobReport
    let queue: Queue
    @Binding var spot: UnitPoint
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            if let frame = queue.frames.current {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 14) {
                        board("Frame", "\(frame.frame)", 100)
                        if let seconds = frame.seconds { board("Render time", Words.clock(seconds), nil) }
                    }
                    .padding(.bottom, 10)
                    rows(frame)
                    if let file = frame.file {
                        heading("Histogram")
                        HistogramView(
                            key: .init(path: file, at: frame.at, side: 2400, look: frame.look ?? job.look))
                    }
                    heading("Automatic checks")
                    ForEach(Self.checks(frame, job, isSeen: frame.brightness != nil), id: \.name) { check in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(check.name).foregroundStyle(palette.quiet)
                            Spacer(minLength: 0)
                            if let isGood = check.isGood { Light(kind: isGood ? .good : .flagged) }
                            Text(check.result).multilineTextAlignment(.trailing)
                        }
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .combine)
                    }
                    if let file = frame.file {
                        heading("Frame \(frame.frame) at 100%")
                        FullFrame(
                            frame: frame.frame, path: file, at: frame.at, look: frame.look ?? job.look,
                            spot: $spot
                        )
                        .frame(
                            height: 160)
                        VStack(alignment: .leading, spacing: 8) {
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: file)])
                            }
                            Button(Self.copies(frame.frame, queue.frames.marked)) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(
                                    Self.command(job.job, frame.frame, queue.frames.marked), forType: .string)
                            }
                            Button("Open log") { queue.logOf = Queue.OpenLog(job: job) }
                        }
                        .buttonStyle(PlainButton()).padding(.top, 14)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
            }
        }
        .background(palette.panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("About this frame")
    }

    /// Says what it is for, because marked frames can be far from the one on screen.
    static func copies(_ frame: Int, _ marked: FrameSet) -> String {
        marked.isEmpty
            ? "Copy re-render command"
            : "Copy command for \(marked.count == 1 ? "marked frame \(marked)" : "\(marked.count) marked frames")"
    }
    /// The marked ones, or this one if none are.
    static func command(_ job: JobID, _ frame: Int, _ marked: FrameSet) -> String {
        "bullpen rerender \(job) \(marked.isEmpty ? "\(frame)" : "\(marked)")"
    }

    private func board(_ title: String, _ text: String, _ width: CGFloat?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(palette.quiet)
            Flap(text: text, size: 38, height: 54, width: width)
        }
        .spoken("\(title) \(text)")
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.strong).padding(.top, 16).padding(.bottom, 6).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func rows(_ frame: FramesAsk.Frame) -> some View {
        let scene = job.details?.scene
        Row(
            "Timecode",
            FrameList.timecode(frame.frame, from: queue.frames.start(of: job), fps: scene?.fps))
        Row(
            "File",
            [
                frame.bytes.map { Words.disk($0) },
                [scene?.bitDepth.map { "\($0)-bit" }, scene?.format.map(Reading.format)].compactMap(\.self)
                    .joined(separator: " "),
            ].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", "))
        Row("Color", Self.color(job, frame))
        Row("Saved", Reading.day(frame.at))
        Row("Samples", scene?.samples.map { "\($0)" })
        Row("Average brightness", frame.brightness.map { Wording.percent($0 * 100) })
        Row("Tries", frame.tries > 1 ? "\(frame.tries)" : nil)
    }

    /// Files that hold light have no colors of their own, so it says whose these are.
    static func color(_ job: JobReport, _ frame: FramesAsk.Frame) -> String? {
        let scene = job.details?.scene
        guard let file = frame.file, ["exr", "hdr"].contains((file as NSString).pathExtension.lowercased())
        else {
            return scene?.color
        }
        if frame.look != nil { return "View transform of an earlier scene version" }
        if job.look != nil {
            return scene?.color.map { "\($0), view transform of the scene" } ?? "View transform of the scene"
        }
        return "Without the view transform of the scene"
    }

    struct Check: Equatable {
        var name: String
        var result: String
        /// `nil` if nobody knows yet.
        var isGood: Bool?
    }

    /// Each says what was really checked, and says so if it wasn't.
    static func checks(_ frame: FramesAsk.Frame, _ job: JobReport, isSeen: Bool) -> [Check] {
        let flags = Dictionary(
            (frame.flags ?? []).map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
        /// - Parameter without: What to say if there was nothing to compare with.
        func check(
            _ name: String, _ kinds: [FrameFlag.Kind], needsLook: Bool = false,
            without: String = "Can't be checked", passed: String = "Passed"
        )
            -> Check
        {
            if let flag = kinds.compactMap({ flags[$0] }).first {
                return Check(name: name, result: flag.detail ?? flag.title, isGood: false)
            }
            if needsLook, !isSeen { return Check(name: name, result: "Not checked yet", isGood: nil) }
            // What the picture check says stands for both of its kinds.
            return kinds.contains { frame.notChecked?.contains($0) == true }
                ? Check(name: name, result: without, isGood: nil)
                : Check(name: name, result: passed, isGood: true)
        }
        var checks = [
            frame.isChecked
                ? check("Read back in full", [.damaged])
                : Check(name: "Read back in full", result: "Can't be checked", isGood: nil),
            check("Frame size", [.wrongSize], needsLook: true, without: "No size to compare with"),
            check(
                "Transparent or solid color", [.transparent, .oneColor], needsLook: true, passed: "Neither"),
            check(
                "Change from adjacent frames", [.jump], needsLook: true, without: "Needs both adjacent frames"
            ),
        ]
        if job.workload != .cpu {
            checks.append(check("GPU reset while rendering", [.gpuReset], passed: "None seen"))
        }
        // A plain command has no scene.
        if job.details?.scene?.isVersionKnown != nil {
            checks.append(
                check("Scene version", [.olderScene], without: "Not known", passed: "Current"))
        }
        if frame.seconds != nil {
            checks.append(
                check("Render time vs. adjacent frames", [.slow], without: "Too few frame times to compare"))
        }
        return checks
    }
}
