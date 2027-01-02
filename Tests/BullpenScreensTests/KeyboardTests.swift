import AppKit
import BullpenCore
import SwiftUI
import Testing

@testable import BullpenScreens

/// Goes through every screen with the Tab key. Buttons only take part while "Keyboard navigation" is on in the settings of
/// macOS, which a test must not change. So it runs only if somebody asks for it with `BULLPEN_KEYBOARD=1`.
@MainActor
@Suite(
    "By keyboard alone", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["BULLPEN_KEYBOARD"] != nil))
struct KeyboardTests {
    /// It is never on the screen, but takes the keys as if it were in front.
    private final class FrontWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
    }

    @Test("Every control that the Tab key reaches shows a ring", arguments: Queue.Screen.allCases)
    func rings(screen: Queue.Screen) async throws {
        let queue = Queue(try busyQueue())
        queue.screen = screen
        await queue.look()
        let (stops, without) = try await walk(MainWindow(queue: queue))
        #expect(stops > 7, "more than the bar at the top")
        // The frames as a whole are one stop, and the arrow keys go through them. The chosen one has a stronger outline.
        #expect(
            without.count == (screen == .frames ? 1 : 0), "stops \(without) on \(screen) don't show a ring")
    }

    /// What the Live screen and the form look like beside their usual state.
    enum State: String, CaseIterable { case image, compared, full, noImage, again }

    @Test(
        "So does every control around an image, a comparison and a job that is submitted again",
        arguments: State.allCases)
    func images(_ state: State) async throws {
        let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = Queue(state == .again ? try busyQueue() : try testQueue(images: folder))
        await queue.look()
        if state == .again {
            await queue.submitAgain(JobID(11))
            #expect(queue.draft.origin != nil)
        } else {
            queue.pick(JobID(state == .noImage ? 27 : 42))
            await queue.look()
            if [.compared, .full].contains(state) { queue.tests.compare() }
            queue.tests.isFull = state == .full
        }
        let (stops, without) = try await walk(MainWindow(queue: queue))
        #expect(stops > 7 && without.isEmpty, "stops \(without) of \(stops) on \(state) don't show a ring")
    }

    /// The contact sheet, a comparison and a playback have one.
    @Test("A slider shows a ring") func slider() async throws {
        let (stops, without) = try await walk(
            VStack(spacing: 40) {
                SmallSlider(title: "Size", value: .constant(0.5), range: 0...1).frame(width: 200)
                SmallSlider(title: "Frame", value: .constant(3), range: 0...9, spoken: "4").frame(width: 200)
                Button("Close") {}.buttonStyle(PlainButton())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).modifier(Looks()))
        #expect(stops == 3 && without.isEmpty, "\(stops) stops, without a ring: \(without)")
    }

    /// - Returns: How many places the Tab key goes to, and which of them don't show it.
    private func walk(_ content: some View) async throws -> (stops: Int, without: [Int]) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try #require(
            NSApplication.shared.isFullKeyboardAccessEnabled,
            "turn on Keyboard navigation in System Settings > Keyboard")
        let view = NSHostingView(rootView: content.environment(\.colorScheme, .light))
        let window = FrontWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 1360, height: 880), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        for _ in 0..<10 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        window.makeFirstResponder(nil)

        var (stops, without) = (0, [Int]())
        var first: NSResponder?
        for step in 1...80 {
            // A text field uses the key itself, to end the typing.
            if let editor = window.firstResponder as? NSTextView {
                editor.insertTab(nil)
            } else {
                window.selectNextKeyView(nil)
            }
            try await Task.sleep(for: .milliseconds(120))
            let place = window.firstResponder
            if step == 1 { first = place } else if place === first { break }
            stops += 1
            // Shows where the typing goes.
            if place is NSTextView { continue }
            if !hasRing(try picture(of: view)) { without.append(step) }
        }
        return (stops, without)
    }

    private func picture(of view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    /// Whether a line somewhere has the color of the ring. Nothing else on these screens is that blue.
    private func hasRing(_ picture: NSBitmapImageRep) -> Bool {
        guard let bytes = picture.bitmapData else { return false }
        let step = picture.bitsPerPixel / 8
        var found = 0
        for y in stride(from: 0, to: picture.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: picture.pixelsWide, by: 3) {
                let at = y * picture.bytesPerRow + x * step
                let (red, green, blue) = (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]))
                if blue > 170, blue - red > 110, blue - green > 80 { found += 1 }
            }
        }
        return found > 20
    }
}
