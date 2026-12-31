import AppKit
import BullpenCore
import BullpenProtocol
import SwiftUI

/// All frames at once, small, to see at a glance which ones stand out.
struct ContactSheet: View {
    let queue: Queue
    /// How many of them there are.
    let rendered: String?
    /// Goes back to one frame.
    let open: () -> Void
    @AppStorage("sheetSize") private var size = 96.0
    @State private var columns = 1
    @FocusState private var isFocused: Bool
    @Environment(\.palette) private var palette

    static let sizes = 96.0...320.0
    private static let gap = 8.0
    private var list: FrameList { queue.frames }

    static func columns(in width: Double, size: Double) -> Int { max(1, Int((width + gap) / (size + gap))) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(
                    [rendered, "Click to mark a frame for re-render", "Double-click to open it"].compactMap(
                        \.self
                    ).joined(
                        separator: ". ")
                ).foregroundStyle(palette.quietOnStage)
                Spacer()
                Text("Thumbnail size").foregroundStyle(palette.quietOnStage).accessibilityHidden(true)
                Slider(value: $size, in: Self.sizes).frame(width: 130).controlSize(.small)
                    .accessibilityLabel("Thumbnail size")
            }
            GeometryReader { place in
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVGrid(
                            columns: Array(
                                repeating: GridItem(.flexible(), spacing: Self.gap),
                                count: Self.columns(in: place.size.width - 8, size: size)),
                            spacing: 10
                        ) {
                            ForEach(list.shown) { frame in
                                SheetFrame(
                                    frame: frame, isPicked: frame.frame == list.picked && isFocused,
                                    side: size > 160 ? 400 : StripFrame.side, look: queue.shown?.look,
                                    mark: { mark(frame.frame) },
                                    open: {
                                        queue.frames.pick(frame.frame)
                                        open()
                                    })
                            }
                        }
                        .padding(4)
                        // Frames of another job have the same numbers, and other pictures.
                        .id(list.job)
                    }
                    .onChange(of: list.picked) { if let picked = list.picked { reader.scrollTo(picked) } }
                }
                .onChange(of: [place.size.width, size], initial: true) {
                    columns = Self.columns(in: place.size.width - 8, size: size)
                }
            }
            .overlay {
                if list.shown.isEmpty {
                    Text(list.all.isEmpty ? Wording.noFrames(queue.shown) : "No frames match this filter")
                        .foregroundStyle(palette.quietOnStage)
                }
            }
        }
        .focusable().focusEffectDisabled().focused($isFocused)
        .onMoveCommand { direction in
            switch direction {
            case .left: queue.frames.move(by: -1)
            case .right: queue.frames.move(by: 1)
            case .up: queue.frames.move(by: -columns)
            case .down: queue.frames.move(by: columns)
            @unknown default: break
            }
        }
        .onKeyPress(.return) {
            open()
            return .handled
        }
        .onKeyPress("m") {
            if let picked = list.picked { mark(picked) }
            return .handled
        }
        .onAppear { isFocused = true }
        .onChange(of: queue.leftSearch) { isFocused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Contact sheet")
    }

    private func mark(_ number: Int) {
        guard let frame = list.all.first(where: { $0.frame == number }) else { return }
        // With the Shift key, everything from the last one to this one.
        if NSEvent.modifierFlags.contains(.shift) {
            let some = list.between(number)
            queue.frames.pick(number)
            isFocused = true
            Task { await queue.mark(some, frame.isMarked != true) }
            return
        }
        queue.frames.pick(number)
        isFocused = true
        Task { await queue.mark(number, frame.isMarked != true) }
    }
}

struct SheetFrame: View {
    let frame: FramesAsk.Frame
    let isPicked: Bool
    let side: Int
    let look: String?
    let mark: () -> Void
    let open: () -> Void
    @State private var picture: Pictures.Picture?
    /// It can't be read.
    @State private var isGone = false
    @Environment(\.palette) private var palette

    private var key: Pictures.Key? {
        frame.file.map { .init(path: $0, at: frame.at, side: side, look: frame.look ?? look) }
    }

    private var shown: Pictures.Picture? { picture ?? key.flatMap(Pictures.shared.known) }

    var body: some View {
        let labels = Self.labels(frame)
        // What a person decided counts more than what a check has found.
        let edge = labels.first.map { color($0) }
        VStack(spacing: 3) {
            Color.hex(0x101111).aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    SmallPicture(picture: shown, isGone: isGone, fills: false)
                }
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 0) {
                        ForEach(labels, id: \.text) { label in
                            Text(label.text).font(.text(11, .semibold)).foregroundStyle(palette.box)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(color(label))
                        }
                    }
                }
                .overlay {
                    if let edge { Rectangle().stroke(edge, lineWidth: 2) }
                    if isPicked {
                        Rectangle().inset(by: edge == nil ? 0 : 3).stroke(palette.text, lineWidth: 2)
                    }
                }
            HStack {
                Text("\(frame.frame)")
                Spacer(minLength: 0)
                Text(frame.seconds.map { Words.clock($0) } ?? "")
                    .foregroundStyle(isSlow ? palette.flagged : palette.quietOnStage)
            }
            .font(.small).lineLimit(1)
        }
        .contentShape(.rect)
        .gesture(TapGesture(count: 2).onEnded(open).exclusively(before: TapGesture().onEnded(mark)))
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
        .accessibilityLabel(StripFrame.words(frame, instead: SmallPicture.instead(shown, isGone: isGone)))
        .accessibilityAddTraits(isPicked ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, open)
        .accessibilityAction(
            named: frame.isMarked == true ? "Unmark frame" : "Mark for re-render", mark)
    }

    /// What a person decided, and what a check has found.
    static func labels(_ frame: FramesAsk.Frame) -> [Label] {
        [
            frame.isMarked == true ? Label(text: "Marked", isMark: true) : nil,
            frame.flags?.first.map { Label(text: $0.short, isMark: false) },
        ].compactMap(\.self)
    }
    struct Label: Equatable {
        var text: String
        var isMark: Bool
    }
    private func color(_ label: Label) -> Color { label.isMark ? palette.amber : palette.flagged }
    private var isSlow: Bool { frame.flags?.contains { $0.kind == .slow } == true }
}
