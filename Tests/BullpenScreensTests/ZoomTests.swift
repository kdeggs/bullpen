import AppKit
import BullpenProtocol
import SwiftUI
import Testing

@testable import BullpenScreens

@Suite("Zooming into images") @MainActor
final class ZoomTests {
    private let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func room(_ width: Double, _ height: Double, in place: CGRect) -> Zoom.Room {
        .init(image: CGSize(width: width, height: height), place: place)
    }
    private let place = CGRect(x: 0, y: 0, width: 960, height: 540)

    // MARK: Size and place

    @Test("At 100%, one pixel of the image is one of the screen, whatever its size")
    func size() {
        let large = room(3840, 2160, in: place)
        #expect(Zoom().rect(in: large) == place)
        #expect(
            Zoom(level: 1).rect(in: large) == CGRect(x: -1440, y: -810, width: 3840, height: 2160))
        #expect(Zoom(level: 1, spot: .topLeading).rect(in: large).origin == .zero)
        #expect(Zoom(level: 1, spot: .bottomTrailing).rect(in: large).origin == CGPoint(x: -2880, y: -1620))
        // One that is smaller than its place is in the middle, and nothing of it can be out of sight.
        let small = room(320, 180, in: place)
        #expect(Zoom().rect(in: small) == place)
        let whole = Zoom(level: 1, spot: .topLeading)
        #expect(whole.rect(in: small) == CGRect(x: 320, y: 180, width: 320, height: 180))
        #expect(!whole.canMove(in: small))
        // An upright one is wide enough to move only up and down.
        let upright = Zoom(level: 1, spot: .zero).rect(in: room(540, 1920, in: place))
        #expect(upright == CGRect(x: 210, y: 0, width: 540, height: 1920))
    }

    @Test("The steps go from all of the image over 100% to 400% and back")
    func steps() {
        func walk(_ room: Zoom.Room, closer: Bool, from start: Zoom = Zoom()) -> [Double?] {
            var (zoom, all) = (start, [Double?]())
            while all.count < 20 {
                let next = zoom.step(closer: closer, in: [room])
                if next.level == zoom.level { break }
                all.append(next.level)
                zoom = next
            }
            return all
        }
        // It fits at 25%, which is no step of its own.
        let large = room(3840, 2160, in: place)
        #expect(walk(large, closer: true) == [0.5, 0.75, 1, 1.5, 2, 3, 4])
        #expect(walk(large, closer: false, from: Zoom(level: 4)) == [3, 2, 1.5, 1, 0.75, 0.5, nil])
        // It fits at 300%, so its pixels are smaller at 100%.
        let small = room(320, 180, in: place)
        #expect(walk(small, closer: false) == [2, 1.5, 1])
        #expect(walk(small, closer: true) == [4])
        #expect(Zoom().at(9, in: [large]).level == 4 && Zoom().at(0.01, in: [large]).level == nil)
        #expect(Zoom().at(1, in: [room(960, 540, in: place)]).level == 1, "the two are the same size")
        #expect(Zoom().title == "Fit" && Zoom(level: 1).title == "100%")
    }

    @Test("What is between two fingers stays there")
    func pinching() {
        let rooms = [room(3840, 2160, in: place)]
        let point = CGPoint(x: 700, y: 200)
        func part(_ zoom: Zoom) -> CGPoint {
            let rect = zoom.rect(in: rooms[0])
            return CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
        }
        var zoom = Zoom()
        let before = part(zoom)
        for level in [0.4, 1, 2.7, 4, 1.3] {
            zoom = zoom.at(level, around: point, in: rooms)
            #expect(abs(part(zoom).x - before.x) < 0.001 && abs(part(zoom).y - before.y) < 0.001)
        }
        let back = zoom.at(nil, in: rooms)
        #expect(back.level == nil && back.at(1.3, in: rooms) == zoom, "the same part is there again")
    }

    @Test("An image follows the pointer and never leaves its place")
    func moving() {
        let room = room(1920, 1080, in: place)
        let zoom = Zoom(level: 1)
        let moved = zoom.moved(by: CGSize(width: 100, height: -50), in: room, of: [room])
        #expect(moved.rect(in: room).origin == CGPoint(x: -380, y: -320))
        let edge = zoom.moved(by: CGSize(width: 9000, height: 9000), in: room, of: [room])
        #expect(edge.rect(in: room).origin == .zero)
        // From an edge, the first step back moves it.
        let back = edge.moved(by: CGSize(width: -10, height: 0), in: room, of: [room])
        #expect(back.rect(in: room).origin == CGPoint(x: -10, y: 0))
        #expect(Zoom().moved(by: CGSize(width: 9, height: 9), in: room, of: [room]) == Zoom())
        #expect(zoom.nudged(1, 0, in: [room]).rect(in: room).minX == -720, "a quarter of what is visible")
    }

    @Test("A drag goes on from where the zoom changed on the way")
    func pull() {
        var pull = Pull()
        let point = CGPoint(x: 5, y: 5)
        _ = pull.follow(point, CGSize(width: 10, height: 0), Zoom(level: 1))
        let on = pull.follow(point, CGSize(width: 30, height: 0), Zoom(level: 1, spot: .zero))
        #expect(on.start.spot == .center && on.way.width == 20)
        let new = pull.follow(point, CGSize(width: 40, height: 0), Zoom(level: 2, spot: .zero))
        #expect(new.start == Zoom(level: 2, spot: .zero) && new.way == .zero)
    }

    @Test("Side by side, both show the same part, each in its own proportions")
    func apart() {
        let wide = room(1920, 1080, in: CGRect(x: 0, y: 0, width: 700, height: 400))
        let upright = room(1080, 1920, in: CGRect(x: 702, y: 0, width: 220, height: 400))
        let rooms = [wide, upright]
        let zoom = Zoom(level: 1).moved(by: CGSize(width: 192, height: 108), in: wide, of: rooms)
        for room in rooms {
            let rect = zoom.rect(in: room)
            #expect(rect.size == room.image)
            #expect(abs((room.place.width / 2 - rect.minX) / rect.width - 0.4) < 0.001)
            #expect(abs((room.place.height / 2 - rect.minY) / rect.height - 0.4) < 0.001)
        }
        // Both can go to their edges, and wait there.
        let edge = zoom.moved(by: CGSize(width: 9000, height: 9000), in: upright, of: rooms)
        #expect(rooms.allSatisfy { edge.rect(in: $0).origin == .zero })
        // The first step from "Fit" makes neither of them smaller.
        let first = Zoom().step(closer: true, in: rooms)
        #expect(rooms.allSatisfy { first.scale(in: $0) >= $0.fit })
    }

    @Test("At 100%, dragging moves the line of a comparison only where the line is")
    func line() {
        #expect(CompareView.takesLine(10, line: 200, canMove: false))
        #expect(!CompareView.takesLine(10, line: 200, canMove: true))
        #expect(CompareView.takesLine(195, line: 200, canMove: true))
    }

    // MARK: Keys and fingers

    private func events(_ zoomer: Zoomer) -> (ZoomEvents.Place, NSWindow) {
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 480, height: 270), styleMask: [.titled],
            backing: .buffered, defer: false)
        let view = ZoomEvents.Place(frame: CGRect(x: 0, y: 0, width: 480, height: 270))
        view.zoomer = zoomer
        window.contentView?.addSubview(view)
        let scale = window.backingScaleFactor
        zoomer.take([
            room(1920, 1080, in: CGRect(x: 0, y: 0, width: 480 * scale, height: 270 * scale))
        ])
        return (view, window)
    }

    @Test("Command with plus, minus and zero zooms, and Shift with the arrow keys moves the image")
    func keys() {
        let zoomer = Zoomer()
        let (view, window) = events(zoomer)
        defer { window.contentView = nil }
        func press(_ text: String, _ flags: NSEvent.ModifierFlags) -> Bool {
            view.takes(
                .keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0)!)
        }
        func arrow(_ key: Int, _ flags: NSEvent.ModifierFlags = [.shift, .function, .numericPad]) -> Bool {
            press(String(UnicodeScalar(key)!), flags)
        }
        #expect(!arrow(NSRightArrowFunctionKey), "there is nothing to move, so the keys do what they did")
        #expect(press("=", .command) && !zoomer.isFit)
        let first = zoomer.zoom.level ?? 0
        #expect(press("+", [.command, .shift]) && zoomer.zoom.level ?? 0 > first)
        #expect(press("-", .command) && zoomer.zoom.level == first)
        zoomer.set(1)
        #expect(arrow(NSRightArrowFunctionKey) && zoomer.zoom.spot.x > 0.5 && zoomer.zoom.spot.y == 0.5)
        #expect(arrow(NSLeftArrowFunctionKey) && abs(zoomer.zoom.spot.x - 0.5) < 1e-9)
        #expect(arrow(NSDownArrowFunctionKey) && zoomer.zoom.spot.y > 0.5)
        #expect(arrow(NSUpArrowFunctionKey) && abs(zoomer.zoom.spot.y - 0.5) < 1e-9)
        #expect(!arrow(NSRightArrowFunctionKey, [.function, .numericPad]), "these go from test to test")
        #expect(!press("+", []) && !press("c", .command))
        #expect(press("0", .command) && zoomer.isFit)

        zoomer.set(1)
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        #expect(!arrow(NSRightArrowFunctionKey), "somebody selects text")
    }

    @Test("Two fingers zoom and move the image, and a page that scrolls past it goes on")
    func fingers() {
        let zoomer = Zoomer()
        let (view, window) = events(zoomer)
        defer { window.contentView = nil }
        let (inside, outside) = (CGPoint(x: 240, y: 135), CGPoint(x: 700, y: 135))
        let way = CGSize(width: -20, height: 0)
        #expect(!view.scroll(by: way, .began, glides: false, at: inside), "all of it is there")
        #expect(!view.pinch(by: 0.5, .began, at: outside) && !view.pinch(by: 0.5, .changed, at: inside))
        #expect(view.pinch(by: 0, .began, at: inside) && zoomer.isFit)
        #expect(view.pinch(by: 1, .changed, at: inside) && !zoomer.isFit)
        #expect(view.pinch(by: -0.499, .ended, at: inside) && zoomer.isFit, "nobody hits it exactly")

        zoomer.set(2)
        #expect(!view.scroll(by: way, [], glides: true, at: inside), "it began elsewhere")
        #expect(view.scroll(by: way, .began, glides: false, at: inside) && zoomer.zoom.spot.x > 0.5)
        let before = zoomer.zoom.spot.x
        #expect(view.scroll(by: way, [], glides: true, at: inside) && zoomer.zoom.spot.x > before)
        #expect(!view.scroll(by: way, .began, glides: false, at: outside))
        #expect(!view.scroll(by: way, .changed, glides: false, at: inside))
        #expect(view.scroll(by: way, [], glides: false, at: inside), "a wheel")
    }

    // MARK: On screen

    private func save(_ name: String, _ width: Int, _ height: Int) throws -> Pictures.Key {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        // Red on the left and blue on the right.
        for (red, x) in [(1.0, 0), (0, width / 2)] {
            context.setFillColor(red: red, green: 0, blue: 1 - red, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: width / 2, height: height))
        }
        let file = folder.appending(path: name)
        let made = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(made, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(made))
        return .init(path: file.path, at: Date(), side: 2400)
    }
    private func whole(_ key: Pictures.Key) -> Pictures.Key {
        var key = key
        key.side = Pictures.Key.whole
        return key
    }

    @MainActor @Observable
    final class Sides {
        var one: Pictures.Key
        var other: Pictures.Key
        init(_ one: Pictures.Key, _ other: Pictures.Key) { (self.one, self.other) = (one, other) }
    }
    private struct Comparing: View {
        let sides: Sides
        let zoomer: Zoomer
        var body: some View {
            CompareView(
                one: .init(key: sides.one, title: "One"), other: .init(key: sides.other, title: "Other"),
                wipe: .constant(0.5), zoomer: zoomer)
        }
    }
    private func show(_ content: some View) -> (NSView, NSWindow) {
        let size = CGSize(width: 480, height: 270)
        let view = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.contentView = view
        view.frame = CGRect(origin: .zero, size: size)
        return (view, window)
    }
    private func wait(_ view: NSView, until isDone: () -> Bool) async throws {
        for _ in 0..<60 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            if isDone() { return }
        }
    }

    @Test("The same place lies under the line, also if one image is a smaller copy")
    func together() async throws {
        let (small, large) = (try save("small.png", 960, 540), try save("large.png", 1920, 1080))
        let zoomer = Zoomer()
        let (view, window) = show(Comparing(sides: Sides(small, large), zoomer: zoomer))
        defer { window.contentView = nil }
        try await wait(view) { !zoomer.rooms.isEmpty }
        zoomer.set(1)
        let scale = window.backingScaleFactor
        /// Whether it is red at some places, with the edge between the colors this far right of the line, in points.
        func isRed(at places: [Double], edge: Double) async throws -> [Bool] {
            zoomer.look(at: UnitPoint(x: 0.5 - edge * scale / 1920, y: 0.5))
            try await wait(view) { [small, large].allSatisfy { Pictures.shared.known(whole($0)) != nil } }
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return places.map { x in
                let color = bitmap.colorAt(
                    x: Int(x / 480 * Double(bitmap.pixelsWide)), y: bitmap.pixelsHigh * 4 / 5)!
                return color.redComponent > color.blueComponent
            }
        }
        #expect(
            try await isRed(at: [204, 236, 264, 276], edge: 30) == [true, true, true, false], "the original")
        #expect(try await isRed(at: [204, 216, 264], edge: -30) == [true, false, false], "the copy")
        #expect(zoomer.rooms.first?.image == CGSize(width: 1920, height: 1080))
    }

    @Test("The originals are opened when somebody zooms in, never more than two, and let go afterwards")
    func memory() async throws {
        let keys = try (0..<5).map { try save("\($0).png", 3000, 1688) }
        func open() -> [Int] { keys.indices.filter { Pictures.shared.known(whole(keys[$0])) != nil } }
        let (sides, zoomer) = (Sides(keys[0], keys[1]), Zoomer())
        let (view, window) = show(Comparing(sides: sides, zoomer: zoomer))
        defer { window.contentView = nil }
        try await wait(view) { Pictures.shared.known(keys[0]) != nil && !zoomer.rooms.isEmpty }
        try await Task.sleep(for: .milliseconds(200))
        #expect(open().isEmpty, "nobody needs them yet")
        zoomer.set(1)
        try await wait(view) { open() == [0, 1] }
        #expect(open() == [0, 1])
        for next in 2..<5 {
            sides.one = keys[next]
            try await wait(view) {
                #expect(open().count <= 2)
                return open() == [1, next]
            }
            #expect(open() == [1, next])
        }
        zoomer.set(nil)
        try await wait(view) { open().isEmpty }
        #expect(open().isEmpty)
    }
}
