import AppKit
import BullpenCore
import BullpenProtocol
import SwiftUI

/// What the frame on screen is compared with. It goes along from frame to frame.
enum Comparison: Hashable {
    /// The version that was replaced last.
    case replaced
    case job(JobID, String)
    case file(String)

    /// The version of a frame that this means. `nil` if that frame has none.
    func version(in versions: [VersionsAsk.Version]) -> VersionsAsk.Version? {
        switch self {
        case .replaced: versions.first { $0.job == nil }
        case .job(let id, _): versions.first { $0.job == id }
        case .file(let path):
            VersionsAsk.Version(
                file: path, at: Pictures.saved(path), name: (path as NSString).lastPathComponent)
        }
    }

    /// What there is to compare with, each once.
    static func choices(_ versions: [VersionsAsk.Version]) -> [(comparison: Comparison, title: String)] {
        var choices: [(Comparison, String)] = []
        if let last = versions.first(where: { $0.job == nil }) {
            choices.append((.replaced, "Previous version, replaced \(Reading.day(last.at))"))
        }
        for version in versions {
            guard let job = version.job, let name = version.name else { continue }
            choices.append((.job(job, name), "\(name), job \(job), \(Reading.day(version.at))"))
        }
        return choices
    }
}

/// Two pictures in the same place. The line between them shows more of one or of the other, and holding F shows only the
/// first one. With different proportions nothing would lie on top of each other, so they stand side by side.
struct CompareView: View {
    struct Side: Equatable {
        /// `nil` until it is known which file it is.
        var key: Pictures.Key?
        var title: String
        /// Only for an image that can also be a small copy.
        var isOriginal: Bool?
        /// A small one that is there while the large one loads.
        var standIn: Pictures.Key?
        /// What to say if there is no picture to wait for.
        var instead: String?
    }
    let one: Side
    let other: Side
    /// From 0 to 1.
    @Binding var wipe: Double
    /// Whether they stand side by side, where the wipe does nothing.
    var isApart: Binding<Bool> = .constant(false)
    let zoomer: Zoomer
    @State var showsOnlyOne = false
    @State private var pictures: [Pictures.Key: Pictures.Picture] = [:]
    @State private var gone: Set<Pictures.Key> = []
    /// Where a drag began, and whether it has the line or the images.
    @State private var grip: (at: CGPoint, isLine: Bool)?
    @State private var pull = Pull()
    @Environment(\.displayScale) private var scale

    /// The sizes are those of the files.
    static func haveSameShape(_ one: Pictures.Picture, _ other: Pictures.Picture) -> Bool {
        let (small, large) = one.width < other.width ? (one, other) : (other, one)
        let height = Double(large.height) * Double(small.width) / Double(max(1, large.width))
        // A smaller version has whole pixels, too.
        return abs(height - Double(small.height)) <= 2
    }
    private var hasOtherShape: Bool {
        guard let one = known(one), let other = known(other) else { return false }
        return !Self.haveSameShape(one, other)
    }
    private static func shape(_ picture: Pictures.Picture?) -> Double? {
        picture.map { Double($0.width) / Double(max(1, $0.height)) }
    }
    private var shape: Double {
        let (one, other) = (Self.shape(known(one)), Self.shape(known(other)))
        // Side by side they are equally high.
        if hasOtherShape, let one, let other { return one + other }
        return other ?? one ?? 16.0 / 9
    }

    var body: some View {
        Fitted(shape: zoomer.isFit ? shape : nil) {
            GeometryReader { place in
                let rooms = rooms(place.size)
                Group {
                    if hasOtherShape, !showsOnlyOne {
                        sideBySide(place.size, rooms)
                    } else {
                        onTop(place.size, rooms.first)
                    }
                }
                .contentShape(.rect)
                .gesture(drag(place.size))
                .onChange(of: rooms, initial: true) { zoomer.take(rooms) }
            }
        }
        .background {
            HeldKey(key: "f") { showsOnlyOne = $0 }
        }
        .onChange(of: hasOtherShape, initial: true) { isApart.wrappedValue = hasOtherShape }
        .task(id: [one.key, other.key]) {
            for key in [other.key, one.key].compactMap(\.self) {
                let new = await Pictures.shared.picture(key)
                guard !Task.isCancelled else { return }
                pictures[key] = new
                if new == nil { gone.insert(key) }
            }
            // The ones from before take much memory.
            pictures = pictures.filter { [one.key, other.key].contains($0.key) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "A, \(words(one).joined(separator: ", ")), beside B, \(words(other).joined(separator: ", "))"
                + (hasOtherShape ? ". \(Self.otherShape)" : "")
        )
        .accessibilityValue(
            [hasOtherShape ? nil : Self.spoken(wipe), zoomer.spoken].compactMap(\.self).joined(
                separator: ", ")
        )
        .accessibilityAdjustableAction { direction in
            wipe = min(1, max(0, wipe + (direction == .increment ? 0.1 : -0.1)))
        }
        .modifier(Zooms(zoomer: zoomer, isDragged: false))
    }

    /// Where the images are. On top of each other, both count in the size of the larger one.
    private func rooms(_ size: CGSize) -> [Zoom.Room] {
        func room(_ picture: Pictures.Picture, _ start: Double, _ width: Double) -> Zoom.Room {
            Zoom.Room(
                image: CGSize(width: picture.width, height: picture.height),
                place: CGRect(x: start, y: 0, width: max(0, width), height: size.height) * scale)
        }
        let (one, other) = (known(one), known(other))
        guard hasOtherShape, let one, let other else {
            return [one, other].compactMap(\.self).max { $0.width < $1.width }.map {
                [room($0, 0, size.width)]
            } ?? []
        }
        if showsOnlyOne { return [room(one, 0, size.width)] }
        // With a line between them.
        let first = size.width * (Self.shape(one) ?? 1) / shape
        return [room(one, 0, first - 1), room(other, first + 1, size.width - first - 1)]
    }

    /// Only an image that is larger than its place can be moved. Then the line has to be hit.
    static func takesLine(_ place: Double, line: Double, canMove: Bool) -> Bool {
        !canMove || abs(place - line) <= 10
    }
    private func drag(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0).onChanged { drag in
            let point = drag.startLocation
            if grip?.at != point {
                let line = size.width * (showsOnlyOne ? 1 : wipe)
                grip = (
                    point, !hasOtherShape && Self.takesLine(point.x, line: line, canMove: zoomer.canMove)
                )
            }
            if grip?.isLine == true {
                wipe = min(1, max(0, drag.location.x / max(1, size.width)))
            } else {
                let (start, way) = pull.follow(point, drag.translation, zoomer.zoom)
                zoomer.move(by: way * scale, from: start, at: point * scale)
            }
        }
        .onEnded { _ in (grip, pull) = (nil, Pull()) }
    }

    static let otherShape = "These images have different proportions"
    static func spoken(_ wipe: Double) -> String { "\(Wording.percent(wipe * 100)) A" }

    private func onTop(_ size: CGSize, _ room: Zoom.Room?) -> some View {
        let edge = showsOnlyOne ? size.width : size.width * wipe
        return ZStack(alignment: .leading) {
            Color.hex(0x101111)
            // With other proportions it has no place under the first one.
            if !hasOtherShape { picture(other, size, room, part: size.width - edge, at: .trailing) }
            picture(one, size, room, part: edge, at: .leading).background(Color.hex(0x101111)).mask(
                alignment: .leading
            ) {
                Rectangle().frame(width: edge)
            }
            Rectangle().fill(.white).frame(width: 2).offset(x: edge - 1).opacity(showsOnlyOne ? 0 : 1)
        }
        .overlay(alignment: .top) {
            let second = label("B", other).opacity(showsOnlyOne ? 0 : 1)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    label("A", one)
                    Spacer(minLength: 0)
                    second
                }
                // An upright image has no room for both in one line.
                VStack(alignment: .leading, spacing: 6) {
                    label("A", one)
                    second.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(12)
        }
    }

    private func sideBySide(_ size: CGSize, _ rooms: [Zoom.Room]) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(zip(["A", "B"], zip([one, other], rooms))), id: \.0) { letter, half in
                let (side, room) = half
                picture(side, CGSize(width: room.place.width / scale, height: size.height), room)
                    .background(Color.hex(0x101111))
                    .overlay(alignment: .topLeading) { label(letter, side).padding(12) }
            }
        }
        .overlay(alignment: .bottom) { Text(Self.otherShape).onPicture().padding(12) }
    }

    private func known(_ side: Side) -> Pictures.Picture? {
        side.key.flatMap { pictures[$0] ?? Pictures.shared.known($0) }
            ?? side.standIn.flatMap(Pictures.shared.known)
    }

    /// - Parameters:
    ///   - part: How much of the width shows this side. Words in place of a picture stay within it.
    ///   - edge: Where that part is.
    @ViewBuilder private func picture(
        _ side: Side, _ size: CGSize, _ room: Zoom.Room?, part: Double? = nil, at edge: Alignment = .center
    ) -> some View {
        if let picture = known(side), let room {
            ZoomedPicture(key: side.key, picture: picture, room: room, zoom: zoomer.zoom)
                .frame(width: size.width, height: size.height)
        } else {
            Text(side.instead ?? (side.key.map(gone.contains) == true ? "Can't open this image" : "Loading"))
                .foregroundStyle(Color.hex(0xc9cecb)).multilineTextAlignment(.center).padding(12)
                .frame(width: max(0, part ?? size.width))
                .frame(width: size.width, height: size.height, alignment: edge)
        }
    }

    /// What it is, and its size once that is known.
    private func words(_ side: Side) -> [String] {
        let size = side.key.flatMap { pictures[$0] ?? Pictures.shared.known($0) }
            .flatMap { Wording.size($0.width, $0.height) }
        let words = size.map { ImageFile.words($0, isOriginal: side.isOriginal) }
        return [side.title, words.map { $0 + (enlarged(side).map { ", at \($0)" } ?? "") }].compactMap(\.self)
    }
    /// Both lie on top of each other, so the one with fewer pixels is enlarged more than the zoom says. It looks softer
    /// then, and that isn't a difference between the renders.
    private func enlarged(_ side: Side) -> String? {
        guard let level = zoomer.zoom.level, !hasOtherShape, let mine = known(side)?.width,
            let most = [known(one)?.width, known(other)?.width].compactMap(\.self).max(), mine < most,
            mine > 0
        else { return nil }
        return Wording.percent(level * 100 * Double(most) / Double(mine))
    }

    private func label(_ letter: String, _ side: Side) -> some View {
        let words = words(side)
        return VStack(alignment: .leading, spacing: 0) {
            if side.isOriginal == nil {
                Text(letter).bold() + Text(" " + words.joined(separator: ", "))
            } else {
                Text(letter).bold() + Text(" " + words[0])
                // Its place stays free until it is known.
                Text(words.count > 1 ? words[1] : " ")
            }
        }
        .onPicture()
    }
}

/// Hears how long a key is held, wherever the keyboard is in the window, unless somebody types.
struct HeldKey: NSViewRepresentable {
    let key: String
    let change: (Bool) -> Void

    final class Place: EventPlace {
        var key = ""
        var change: (Bool) -> Void = { _ in }
        private var isHeld = false
        override var events: NSEvent.EventTypeMask { [.keyDown, .keyUp] }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            // Another window hears when it is let go.
            NotificationCenter.default.addObserver(
                self, selector: #selector(letGo), name: NSWindow.didResignKeyNotification, object: window)
        }
        @objc private func letGo() { hold(false) }
        private func hold(_ isHeld: Bool) {
            guard isHeld != self.isHeld else { return }
            self.isHeld = isHeld
            change(isHeld)
        }

        override func takes(_ event: NSEvent) -> Bool {
            guard event.window === window, event.charactersIgnoringModifiers?.lowercased() == key else {
                return false
            }
            if event.type == .keyUp {
                defer { hold(false) }
                return isHeld
            }
            guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
                !(window?.firstResponder is NSText)
            else { return false }
            hold(true)
            return true
        }
    }
    func makeNSView(context: Context) -> Place { Place() }
    func updateNSView(_ view: Place, context: Context) { (view.key, view.change) = (key, change) }
}
