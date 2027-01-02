import AppKit
import BullpenCore
import Observation
import SwiftUI

/// How large an image is on screen, and which part of it is there. Everything is in pixels of the screen.
struct Zoom: Equatable {
    /// How many pixels of the screen one of the image takes, so 1 is 100%. `nil` if all of it fits into its place.
    var level: Double?
    /// The middle of what is visible, as a part of the image.
    var spot = UnitPoint.center

    /// An image and the place for it.
    struct Room: Equatable {
        /// As many pixels as its file has. A smaller version of the same image counts in the size of the larger one.
        var image: CGSize
        var place: CGRect
        init(image: CGSize, place: CGRect) { (self.image, self.place) = (image, place) }
        /// - Parameters:
        ///   - size: Of the whole view, in points.
        ///   - scale: Of the screen.
        init(_ picture: Pictures.Picture, _ size: CGSize, scale: Double) {
            image = CGSize(width: picture.width, height: picture.height)
            place = CGRect(origin: .zero, size: size) * scale
        }
        var fit: Double { min(place.width / max(1, image.width), place.height / max(1, image.height)) }
    }

    static let most = 4.0
    static let levels = [0.1, 0.25, 0.5, 0.75, 1, 1.5, 2, 3, most]

    /// Of two images side by side, the one that has to shrink more to fit.
    static func fit(_ rooms: [Room]) -> Double? { rooms.map(\.fit).min() }
    /// The smallest and the largest level. A small image can be larger than 100% when it fits.
    private static func range(_ fit: Double) -> ClosedRange<Double> { min(fit, 1)...max(fit, most) }
    static func choices(in rooms: [Room]) -> [Double] {
        fit(rooms).map { fit in levels.filter { range(fit).contains($0) } } ?? levels
    }

    static func title(_ level: Double?) -> String { level.map { Wording.percent($0 * 100) } ?? "Fit" }
    var title: String { Self.title(level) }

    // MARK: Where an image is

    func scale(in room: Room) -> Double {
        // Beside one that had to shrink more, zooming in doesn't make the other one smaller.
        level.map { max($0, min(room.fit, 1)) } ?? room.fit
    }
    private func size(in room: Room) -> CGSize {
        let scale = scale(in: room)
        return CGSize(width: room.image.width * scale, height: room.image.height * scale)
    }
    /// The whole image, from the corner of its place. It covers that place, or is in the middle if it is smaller.
    func rect(in room: Room) -> CGRect {
        func along(_ length: Double, _ place: Double, _ spot: Double) -> (start: Double, length: Double) {
            let length = length.rounded()
            guard length > place else { return (((place - length) / 2).rounded(), length) }
            return (min(0, max(place - length, place / 2 - spot * length)).rounded(), length)
        }
        let size = size(in: room)
        let x = along(size.width, room.place.width, spot.x)
        let y = along(size.height, room.place.height, spot.y)
        return CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }
    func canMove(in room: Room) -> Bool {
        let size = size(in: room)
        return level != nil && (size.width > room.place.width + 0.5 || size.height > room.place.height + 0.5)
    }
    /// The nearest spot that can stand in the middle. From one beyond, the first steps back would show nothing new. Of two
    /// images, the one that has more to show decides, and the other one stops at its edge.
    private func limited(in rooms: [Room]) -> Zoom {
        func limit(_ value: Double, _ halves: [Double]) -> Double {
            let half = min(0.5, halves.min() ?? 0.5)
            return min(1 - half, max(half, value))
        }
        let sizes = rooms.map { (place: $0.place.size, image: size(in: $0)) }
        var zoom = self
        zoom.spot = UnitPoint(
            x: limit(spot.x, sizes.map { $0.place.width / 2 / max(1, $0.image.width) }),
            y: limit(spot.y, sizes.map { $0.place.height / 2 / max(1, $0.image.height) }))
        return zoom
    }

    // MARK: Changing it

    /// - Parameter point: What stays where it is, such as the place between two fingers. Without one, the middle does.
    func at(_ new: Double?, around point: CGPoint? = nil, in rooms: [Room]) -> Zoom {
        var zoom = self
        zoom.level = new
        guard let new, let fit = Self.fit(rooms) else { return zoom }
        let range = Self.range(fit)
        let level = min(range.upperBound, max(range.lowerBound, new))
        zoom.level = level == fit && fit != 1 ? nil : level
        // The spot is kept, so that whoever goes back from "Fit" sees the same part again.
        guard zoom.level != nil else { return zoom }
        if let point, let room = rooms.first(where: { $0.place.contains(point) }) {
            let (before, after) = (rect(in: room), zoom.size(in: room))
            let middle = CGPoint(x: room.place.midX - point.x, y: room.place.midY - point.y)
            let (x, y) = (point.x - room.place.minX - before.minX, point.y - room.place.minY - before.minY)
            zoom.spot = UnitPoint(
                x: x / max(1, before.width) + middle.x / max(1, after.width),
                y: y / max(1, before.height) + middle.y / max(1, after.height))
        }
        return zoom.limited(in: rooms)
    }

    /// The next level, where "Fit" is one of them.
    func step(closer: Bool, in rooms: [Room]) -> Zoom {
        guard let fit = Self.fit(rooms) else { return self }
        let now = level ?? fit
        let all = Self.choices(in: rooms) + [fit]
        // What nobody could see isn't a step.
        let next =
            closer ? all.filter { $0 > now * 1.001 }.min() : all.filter { $0 < now * 0.999 }.max()
        return next.map { at($0, in: rooms) } ?? self
    }

    /// The image follows a finger or the pointer.
    func moved(by way: CGSize, in room: Room, of rooms: [Room]) -> Zoom {
        guard canMove(in: room) else { return self }
        var zoom = limited(in: rooms)
        let size = size(in: room)
        zoom.spot.x -= way.width / max(1, size.width)
        zoom.spot.y -= way.height / max(1, size.height)
        return zoom.limited(in: rooms)
    }
    /// A quarter of what is visible, for whoever can't drag.
    func nudged(_ x: Double, _ y: Double, in rooms: [Room]) -> Zoom {
        guard let room = rooms.first(where: canMove) else { return self }
        let way = CGSize(width: -x * room.place.width / 4, height: -y * room.place.height / 4)
        return moved(by: way, in: room, of: rooms)
    }
}

/// The zoom of what is on screen. The keys, two fingers, the pointer, VoiceOver and the control all change it here.
@MainActor @Observable
final class Zoomer {
    private(set) var zoom = Zoom()
    /// As they were drawn last.
    private(set) var rooms: [Zoom.Room] = []
    @ObservationIgnored private var job: JobID?

    /// Another job begins with "Fit".
    func show(_ job: JobID?) {
        if job != self.job { reset() }
        self.job = job
    }
    func reset() { zoom = Zoom() }
    func take(_ rooms: [Zoom.Room]) { if self.rooms != rooms { self.rooms = rooms } }

    var isFit: Bool { zoom.level == nil }
    var canMove: Bool { rooms.contains { zoom.canMove(in: $0) } }
    var choices: [Double] { Zoom.choices(in: rooms) }
    /// What VoiceOver says with the image. `nil` if that is all there.
    var spoken: String? { isFit ? nil : "zoom \(zoom.title)" }

    func set(_ level: Double?, around point: CGPoint? = nil) {
        zoom = zoom.at(level, around: point, in: rooms)
    }
    func look(at spot: UnitPoint) { zoom.spot = spot }
    func step(closer: Bool) {
        zoom = zoom.step(closer: closer, in: rooms)
        announce()
    }
    func fit() {
        set(nil)
        announce()
    }
    private func announce() { AccessibilityNotification.Announcement(zoom.title).post() }

    /// - Parameters:
    ///   - start: What it was when a drag began. `nil` for a step from where it is.
    ///   - point: Which of two images is moved. The other one goes along.
    func move(by way: CGSize, from start: Zoom? = nil, at point: CGPoint) {
        guard let room = rooms.first(where: { $0.place.contains(point) }) else { return }
        zoom = (start ?? zoom).moved(by: way, in: room, of: rooms)
    }
    func nudge(_ x: Double, _ y: Double) {
        zoom = zoom.nudged(x, y, in: rooms)
    }
}

// MARK: - On screen

/// An image at its place. Large pixels keep their edges, because whoever looks that closely wants to see them.
struct PlacedImage: View {
    let image: CGImage
    /// In pixels of the screen.
    let rect: CGRect
    /// Of the screen.
    let scale: Double
    var isFit = false

    var body: some View {
        let size = rect.width / Double(max(1, image.width))
        Image(decorative: image, scale: 1).resizable()
            .interpolation(!isFit && (abs(size - 1) < 1e-6 || size >= 2) ? .none : .high)
            .frame(width: rect.width / scale, height: rect.height / scale)
            .offset(x: rect.minX / scale, y: rect.minY / scale)
            .frame(
                minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading
            )
            .clipped()
    }
}

/// An image with its zoom. The file is opened at full size once the smaller version has too few pixels, and let go when it
/// isn't needed any more.
struct ZoomedPicture: View {
    /// Of the file. `nil` until it is known which one it is.
    let key: Pictures.Key?
    /// The one that is there already.
    let picture: Pictures.Picture
    let room: Zoom.Room
    let zoom: Zoom
    @State private var whole: (key: Pictures.Key, image: CGImage)?
    @Environment(\.displayScale) private var scale

    private var wanted: Pictures.Key? {
        guard var key, zoom.level != nil, zoom.rect(in: room).width >= Double(picture.image.width) else {
            return nil
        }
        key.side = Pictures.Key.whole
        return key
    }

    var body: some View {
        let whole = whole.flatMap { $0.key == wanted ? $0.image : nil }
        PlacedImage(
            image: whole ?? picture.image, rect: zoom.rect(in: room), scale: scale, isFit: zoom.level == nil
        )
        .task(id: wanted) {
            // First this one goes, and then the next one is opened.
            if self.whole?.key != wanted { self.whole = nil }
            guard let wanted, let new = await Pictures.shared.picture(wanted), !Task.isCancelled else {
                return
            }
            self.whole = (wanted, new.image)
        }
    }
}

/// As large as its shape allows, or all of the room there is.
struct Fitted: Layout {
    /// Width by height. `nil` for all of the room.
    let shape: Double?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 180))
        guard let shape, shape > 0 else { return size }
        // On a page that scrolls, only the width is given.
        let width = proposal.height == nil ? size.width : min(size.width, size.height * shape)
        return CGSize(width: width, height: width / shape)
    }
    func placeSubviews(in place: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: place.origin, proposal: ProposedViewSize(place.size)) }
    }
}

/// Says the zoom and changes it.
struct ZoomChoice: View {
    let zoomer: Zoomer
    static let help = """
        At 100%, one pixel of the file is one pixel of your screen. Zoom by pinching, or with Command-Plus and \
        Command-Minus, and press Command-0 to fit the image again. To move around, scroll, drag, or hold Shift and use the \
        arrow keys
        """

    var body: some View {
        Choice(
            title: "Zoom", shown: zoomer.zoom.title,
            options: [("", Zoom.title(nil))] + zoomer.choices.map { ("\($0)", Zoom.title($0)) }
        ) { zoomer.set(Double($0)) }
        .help(Self.help)
    }
}

/// An image that is dragged. It follows from where it was at the beginning, so that beyond an edge the pointer doesn't lose
/// its place.
struct Pull {
    private var began: (at: CGPoint, zoom: Zoom, way: CGSize)?

    /// - Returns: How far it has gone, and from where. It begins anew if the zoom changes on the way.
    mutating func follow(_ point: CGPoint, _ way: CGSize, _ zoom: Zoom) -> (start: Zoom, way: CGSize) {
        if let began, began.at == point, began.zoom.level == zoom.level {
            return (
                began.zoom, CGSize(width: way.width - began.way.width, height: way.height - began.way.height)
            )
        }
        began = (point, zoom, way)
        return (zoom, .zero)
    }
}

/// What can zoom and move an image, beside the control.
struct Zooms: ViewModifier {
    /// `nil` where an image is only shown.
    let zoomer: Zoomer?
    /// Whether dragging moves the image everywhere.
    var isDragged = true
    @State private var pull = Pull()
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        if let zoomer {
            content.contentShape(.rect)
                .gesture(drag(zoomer), isEnabled: isDragged && zoomer.canMove)
                .background { ZoomEvents(zoomer: zoomer) }
                .accessibilityActions {
                    Button("Zoom in") { zoomer.step(closer: true) }
                    Button("Zoom out") { zoomer.step(closer: false) }
                    if zoomer.canMove {
                        Button("Move left") { zoomer.nudge(-1, 0) }
                        Button("Move right") { zoomer.nudge(1, 0) }
                        Button("Move up") { zoomer.nudge(0, -1) }
                        Button("Move down") { zoomer.nudge(0, 1) }
                    }
                }
        } else {
            content
        }
    }

    private func drag(_ zoomer: Zoomer) -> some Gesture {
        DragGesture().onChanged {
            let (start, way) = pull.follow($0.startLocation, $0.translation, zoomer.zoom)
            zoomer.move(by: way * scale, from: start, at: $0.startLocation * scale)
        }
        .onEnded { _ in pull = Pull() }
    }
}

extension CGSize {
    static func * (size: CGSize, scale: Double) -> CGSize {
        CGSize(width: size.width * scale, height: size.height * scale)
    }
}
extension CGPoint {
    static func * (point: CGPoint, scale: Double) -> CGPoint {
        CGPoint(x: point.x * scale, y: point.y * scale)
    }
}

extension CGRect {
    static func * (rect: CGRect, scale: Double) -> CGRect {
        CGRect(origin: rect.origin * scale, size: rect.size * scale)
    }
}

/// Two fingers on the image, and keys wherever the keyboard is in the window.
struct ZoomEvents: NSViewRepresentable {
    let zoomer: Zoomer

    final class Place: EventPlace {
        var zoomer: Zoomer?
        /// The level that the fingers have reached, also where it isn't allowed.
        private var pinched: Double?
        /// Whether the scrolling that is under way began on the image. A page that glides past isn't stopped by it.
        private var isScrolling = false
        override var events: NSEvent.EventTypeMask { [.keyDown, .magnify, .scrollWheel] }
        override var isFlipped: Bool { true }

        override func takes(_ event: NSEvent) -> Bool {
            guard event.window === window else { return false }
            switch event.type {
            case .keyDown: return takesKey(event)
            case .magnify:
                return pinch(
                    by: event.magnification, event.phase, at: convert(event.locationInWindow, from: nil))
            case .scrollWheel:
                // A wheel counts in lines.
                let step = event.hasPreciseScrollingDeltas ? 1.0 : 10
                return scroll(
                    by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY) * step,
                    event.phase, glides: event.momentumPhase != [],
                    at: convert(event.locationInWindow, from: nil))
            default: return false
            }
        }
        private var scale: Double { Double(window?.backingScaleFactor ?? 1) }

        private func takesKey(_ event: NSEvent) -> Bool {
            guard let zoomer else { return false }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if flags == .command || flags == [.command, .shift] {
                switch event.charactersIgnoringModifiers {
                // On many keyboards, plus is above the equals sign.
                case "+", "=": zoomer.step(closer: true)
                case "-": zoomer.step(closer: false)
                case "0": zoomer.fit()
                default: return false
                }
                return true
            }
            guard flags == .shift, zoomer.canMove, !(window?.firstResponder is NSText) else { return false }
            switch event.specialKey {
            case .leftArrow: zoomer.nudge(-1, 0)
            case .rightArrow: zoomer.nudge(1, 0)
            case .upArrow: zoomer.nudge(0, -1)
            case .downArrow: zoomer.nudge(0, 1)
            default: return false
            }
            return true
        }

        func pinch(by part: Double, _ phase: NSEvent.Phase, at point: CGPoint) -> Bool {
            guard let zoomer, let fit = Zoom.fit(zoomer.rooms) else { return false }
            if phase.contains(.began) {
                pinched = visibleRect.contains(point) ? zoomer.zoom.level ?? fit : nil
            }
            guard let pinched else { return false }
            let next = pinched * (1 + part)
            self.pinched = phase.isDisjoint(with: [.ended, .cancelled]) ? next : nil
            // Nobody hits it exactly.
            zoomer.set(abs(next / fit - 1) < 0.02 ? nil : next, around: point * scale)
            return true
        }

        func scroll(by way: CGSize, _ phase: NSEvent.Phase, glides: Bool, at point: CGPoint) -> Bool {
            guard let zoomer else { return false }
            // A wheel has no beginning, so each of its steps counts by itself.
            if !phase.isDisjoint(with: [.began, .mayBegin]) || phase.isEmpty && !glides {
                isScrolling = visibleRect.contains(point) && zoomer.canMove
            }
            if isScrolling { zoomer.move(by: way * scale, at: point * scale) }
            return isScrolling
        }
    }
    func makeNSView(context: Context) -> Place { Place() }
    func updateNSView(_ view: Place, context: Context) { view.zoomer = zoomer }
}

/// Hears events anywhere in its window before anything else does.
class EventPlace: NSView {
    private var monitor: Any?
    var events: NSEvent.EventTypeMask { [] }
    /// Whether the event is used up, so that nothing else gets it.
    func takes(_ event: NSEvent) -> Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.takes(event) == true } ? nil : event
        }
    }
}
