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
    @State private var stripPlace = ScrollPosition(idType: Int.self)
    /// The middle of what is shown at 100%, as a part of the picture.
    @State private var spot = UnitPoint.center
    @FocusState private var isFocused: Bool
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    private var list: FrameList { queue.frames }

    var body: some View {
        if let job = queue.shown, job.framesTotal != nil || !list.all.isEmpty {
            HStack(spacing: 0) {
                stage(job).frame(maxWidth: .infinity, maxHeight: .infinity)
                palette.line.frame(width: 1)
                FrameFacts(job: job, queue: queue, spot: $spot).frame(width: 290)
            }
        } else {
            VStack(spacing: 10) {
                Text(queue.shown == nil ? "No render yet" : "This job runs as one piece").font(.title)
                Text("Frames of a render appear here as soon as they are finished.").foregroundStyle(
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
                if isFull, let file = list.current?.file {
                    FullFrame(path: file, at: list.current!.at, spot: $spot)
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
            controls(job)
            strip
            track(job)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(palette.stage)
        .focusable().focusEffectDisabled().focused($isFocused)
        .onMoveCommand { direction in
            switch direction {
            case .left: queue.frames.move(by: -1)
            case .right: queue.frames.move(by: 1)
            default: break
            }
        }
        .onAppear { isFocused = true }
    }

    static func latest(_ frame: FramesAsk.Frame) -> JobReport.LatestFrame {
        .init(frame: frame.frame, file: frame.file, seconds: frame.seconds, at: frame.at)
    }

    // MARK: Above the picture

    private func head(_ job: JobReport) -> some View {
        HStack(spacing: 8) {
            AppIcon(path: AppIcon.path(of: job.program), size: 22)
            WhichJob(queue: queue)
            Spacer(minLength: 12)
            ForEach(FrameList.Filter.allCases, id: \.self) { filter in
                let count = list.count(filter)
                if filter == .all || count > 0 || list.filter == filter {
                    Button("\(filter.title) \(count)") { queue.frames.filter = filter }
                        .buttonStyle(PlainButton(isOn: list.filter == filter))
                        .accessibilityAddTraits(list.filter == filter ? .isSelected : [])
                }
            }
            Choice(
                title: "Order", shown: list.order.title,
                options: FrameList.Order.allCases.map { ($0.rawValue, $0.title) }
            ) { queue.frames.order = FrameList.Order(rawValue: $0) ?? .number }
        }
        .lineLimit(1)
    }

    // MARK: Below it

    private func controls(_ job: JobReport) -> some View {
        HStack(spacing: 8) {
            if let frame = list.current {
                Button(frame.isMarked == true ? "Take the mark away" : "Mark for re-render") {
                    Task { await queue.mark(frame.frame, frame.isMarked != true) }
                }
                .buttonStyle(PlainButton()).keyboardShortcut("m", modifiers: [])
            }
            Button("Composition grid") { hasGrid.toggle() }.buttonStyle(PlainButton(isOn: hasGrid)).disabled(
                isFull)
            Button("100%") { isFull.toggle() }.buttonStyle(PlainButton(isOn: isFull))
                .help("One pixel of the file is one pixel of the screen")
            Spacer()
            if let again = job.details?.framesAgain {
                Text("\(Words.count(again.count, "frame")) will render again").foregroundStyle(
                    palette.quietOnStage)
            }
            let marked = list.marked
            if !marked.isEmpty {
                Button("Re-render marked (\(marked.count))") { Task { await queue.rerender(marked) } }
                    .buttonStyle(PlainButton(isOn: true))
            }
        }
    }

    private var strip: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 6) {
                ForEach(list.shown) { frame in
                    StripFrame(frame: frame, isPicked: frame.frame == list.picked) {
                        queue.frames.pick(frame.frame)
                        isFocused = true
                    }
                }
            }
            .scrollTargetLayout()
            .padding(2)
        }
        .scrollPosition($stripPlace, anchor: .center)
        .frame(height: 76)
        // Again when the list is another one, because the frame then stands somewhere else.
        .onChange(of: [list.picked, list.shown.count, list.shown.first?.frame], initial: true) {
            if let picked = list.picked { stripPlace.scrollTo(id: picked, anchor: .center) }
        }
        .overlay {
            if list.shown.isEmpty {
                Text(list.all.isEmpty ? "No frame is finished yet" : "No frames here").foregroundStyle(
                    palette.quietOnStage)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Frames")
    }

    private func track(_ job: JobReport) -> some View {
        let frames = job.details?.frames ?? FrameSet(list.all.map(\.frame))
        let (first, last) = (frames.first ?? 0, frames.ranges.last?.upperBound ?? 0)
        func place(_ frame: Int) -> Double { last > first ? Double(frame - first) / Double(last - first) : 0 }
        return VStack(spacing: 2) {
            Seam(
                part: Double(job.framesDone ?? list.all.count) / Double(max(1, frames.count)), hasBall: false
            )
            .overlay {
                GeometryReader { room in
                    ForEach(Array(list.marked.frames.prefix(500)), id: \.self) { frame in
                        palette.amber.frame(width: 3, height: 24).position(
                            x: place(frame) * room.size.width, y: 12)
                    }
                    if let picked = list.picked {
                        palette.text.frame(width: 2, height: 26).position(
                            x: place(picked) * room.size.width, y: 12)
                    }
                    Color.clear.contentShape(.rect).gesture(
                        DragGesture(minimumDistance: 0).onChanged { drag in
                            let part = min(1, max(0, drag.location.x / max(1, room.size.width)))
                            let wanted = first + Int((part * Double(last - first)).rounded())
                            let near = list.all.min { abs($0.frame - wanted) < abs($1.frame - wanted) }
                            if let near { queue.frames.pick(near.frame) }
                        })
                }
            }
            HStack {
                Text("\(first)")
                Spacer()
                Text(
                    "\(scheme == .dark ? "White" : "Black"): this frame. Amber: marked for re-render. Gray: not rendered yet"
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
private struct WhichJob: View {
    let queue: Queue

    var body: some View {
        Menu {
            ForEach(queue.unfinished + (queue.status?.ended ?? []), id: \.job) { job in
                Button("\(job.name), \(Reading.state(job))") { queue.pick(job.job) }
            }
        } label: {
            HStack(spacing: 7) {
                Text(queue.shown?.name ?? "Choose a job").font(.title)
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
            }
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
        .accessibilityLabel("Job").accessibilityValue(queue.shown?.name ?? "None")
    }
}

private struct StripFrame: View {
    let frame: FramesAsk.Frame
    let isPicked: Bool
    let pick: () -> Void
    @State private var picture: Pictures.Picture?
    @Environment(\.palette) private var palette

    private var key: Pictures.Key? { frame.file.map { .init(path: $0, at: frame.at, side: 160) } }
    private var words: String {
        ([
            "Frame \(frame.frame)", frame.seconds.map { "rendered in \(Words.clock($0))" },
            frame.isMarked == true ? "marked" : nil,
        ].compactMap(\.self) + (frame.flags ?? []).map(\.title)).joined(separator: ", ")
    }

    var body: some View {
        Button(action: pick) {
            VStack(spacing: 3) {
                ZStack {
                    Color.hex(0x101111)
                    if let picture = picture ?? key.flatMap(Pictures.shared.known) {
                        Image(decorative: picture.image, scale: 1).resizable().scaledToFill()
                    }
                }
                .frame(width: 92, height: 52).clipped()
                .overlay(alignment: .topTrailing) {
                    if frame.flags?.isEmpty == false { Light(kind: .look).padding(4) }
                }
                .overlay {
                    Rectangle().stroke(
                        isPicked ? palette.text : frame.isMarked == true ? palette.amber : .clear,
                        lineWidth: 2)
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
        .buttonStyle(.plain)
        .task(id: key) { if let key, let new = await Pictures.shared.picture(key) { picture = new } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words)
        .accessibilityAddTraits(isPicked ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, pick)
    }
}

// MARK: - 100%

/// The whole picture with one pixel of the file on one pixel of the screen.
struct FullFrame: View {
    let path: String
    let at: Date
    @Binding var spot: UnitPoint
    @State private var image: CGImage?
    @State private var isGone = false
    @State private var began: UnitPoint?
    @Environment(\.displayScale) private var scale

    var body: some View {
        GeometryReader { place in
            ZStack {
                Color.hex(0x101111)
                if let image {
                    let size = (Double(place.size.width * scale), Double(place.size.height * scale))
                    let part = Self.part(of: image, around: spot, size.0, size.1)
                    if let cut = image.cropping(to: part) {
                        Image(decorative: cut, scale: scale).interpolation(.none)
                    }
                } else if isGone {
                    Text("This picture can't be opened").foregroundStyle(Color.hex(0xc9cecb))
                }
            }
            .contentShape(.rect)
            .gesture(
                DragGesture().onChanged { drag in
                    guard let image else { return }
                    let start = began ?? spot
                    began = start
                    spot = UnitPoint(
                        x: min(1, max(0, start.x - drag.translation.width * scale / Double(image.width))),
                        y: min(1, max(0, start.y - drag.translation.height * scale / Double(image.height))))
                }.onEnded { _ in began = nil })
        }
        .clipped()
        .task(id: "\(path)\(at)") {
            let new = await Pictures.shared.full(path, at)
            (image, isGone) = (new, new == nil)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(isGone ? "This picture can't be opened" : "The frame at 100%")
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
                    heading("Automatic checks")
                    ForEach(Self.checks(frame, job, isSeen: frame.brightness != nil), id: \.name) { check in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(check.name).foregroundStyle(palette.quiet)
                            Spacer(minLength: 0)
                            if let isGood = check.isGood { Light(kind: isGood ? .good : .look) }
                            Text(check.result).multilineTextAlignment(.trailing)
                        }
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .combine)
                    }
                    if let file = frame.file {
                        heading("Frame \(frame.frame) at 100%")
                        FullFrame(path: file, at: frame.at, spot: $spot).frame(height: 160)
                        VStack(alignment: .leading, spacing: 8) {
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: file)])
                            }
                            Button("Copy re-render command") {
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
        Row("Timecode", FrameList.timecode(frame.frame, fps: scene?.fps))
        Row(
            "File",
            [
                frame.bytes.map { Words.disk($0) },
                [scene?.bitDepth.map { "\($0)-bit" }, scene?.format.map(Reading.format)].compactMap(\.self)
                    .joined(separator: " "),
            ].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", "))
        Row("Saved", Reading.day(frame.at))
        Row("Samples", scene?.samples.map { "\($0)" })
        Row("Average brightness", frame.brightness.map { Wording.percent($0 * 100) })
        Row("Tries", frame.tries > 1 ? "\(frame.tries)" : nil)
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
        func check(_ name: String, _ kinds: [FrameFlag.Kind], needsLook: Bool = false) -> Check {
            if let flag = kinds.compactMap({ flags[$0] }).first {
                return Check(name: name, result: flag.detail ?? flag.title, isGood: false)
            }
            return needsLook && !isSeen
                ? Check(name: name, result: "Not looked at yet", isGood: nil)
                : Check(name: name, result: "Passed", isGood: true)
        }
        var checks = [
            frame.isChecked
                ? check("Read back in full", [.damaged])
                : Check(name: "Read back in full", result: "Can't be checked", isGood: nil),
            check("Has the right size", [.wrongSize], needsLook: true),
            check("Not empty or a solid color", [.transparent, .oneColor], needsLook: true),
            check("No sudden jump", [.jump], needsLook: true),
        ]
        if job.workload != .cpu { checks.append(check("No GPU reset while rendering", [.gpuReset])) }
        checks.append(check("Rendered from the current scene", [.olderScene]))
        if frame.seconds != nil { checks.append(check("Render time beside adjacent frames", [.slow])) }
        return checks
    }
}
