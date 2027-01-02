import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing

@testable import BullpenScreens

@Suite("Comparing two pictures") @MainActor
final class CompareTests {
    private let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func save(_ name: String, _ width: Int, _ height: Int, red: Double, blue: Double) throws
        -> Pictures.Key
    {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let file = folder.appending(path: name)
        let made = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(made, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(made))
        return .init(path: file.path, at: Date(), side: 2400)
    }

    /// The colors at some places, from 0 to 1 across and down.
    private func colors(
        _ one: Pictures.Key, _ other: Pictures.Key, zoomer: Zoomer = Zoomer(), showsOnlyOne: Bool = false,
        at places: [(Double, Double)]
    )
        async throws
        -> [NSColor]
    {
        let size = CGSize(width: 480, height: 270)
        let view = NSHostingView(
            rootView: CompareView(
                one: .init(key: one, title: "One"), other: .init(key: other, title: "Other"),
                wipe: .constant(0.5), zoomer: zoomer, showsOnlyOne: showsOnlyOne))
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.contentView = view
        view.frame = CGRect(origin: .zero, size: size)
        for _ in 0..<8 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return places.compactMap { x, y in
            bitmap.colorAt(x: Int(x * Double(bitmap.pixelsWide)), y: Int(y * Double(bitmap.pixelsHigh)))
        }
    }

    @Test("Where one picture is missing, the other one doesn't stand in for it")
    func missing() async throws {
        let blue = try save("blue.png", 480, 270, red: 0, blue: 1)
        let gone = Pictures.Key(path: folder.path + "/none.png", at: Date(), side: 2400)
        let seen = try await colors(gone, blue, at: [(0.1, 0.8), (0.9, 0.8)])
        #expect(seen[0].blueComponent < 0.2 && seen[1].blueComponent > 0.8)
    }

    @Test("Pictures of different shapes stand side by side, each of them whole")
    func shape() async throws {
        let red = try save("red.png", 270, 270, red: 1, blue: 0)
        let blue = try save("blue.png", 480, 270, red: 0, blue: 1)
        // Equally high, they are 172 and 305 points wide.
        let seen = try await colors(red, blue, at: [(0.03, 0.5), (0.3, 0.5), (0.42, 0.5), (0.97, 0.5)])
        #expect(seen[0].redComponent > 0.8 && seen[1].redComponent > 0.8, "all of it, whatever the wipe says")
        #expect(seen[2].blueComponent > 0.8 && seen[3].blueComponent > 0.8)
        let only = try await colors(red, blue, showsOnlyOne: true, at: [(0.5, 0.5), (0.9, 0.5)])
        #expect(only[0].redComponent > 0.8 && only[1].blueComponent < 0.2)
    }

    @Test("A smaller version of the same image lies on top of the larger one")
    func sizes() async throws {
        let red = try save("small.png", 161, 90, red: 1, blue: 0)
        let blue = try save("blue.png", 1920, 1080, red: 0, blue: 1)
        let seen = try await colors(red, blue, at: [(0.02, 0.5), (0.48, 0.97), (0.52, 0.97), (0.98, 0.5)])
        #expect(seen[0].redComponent > 0.8 && seen[1].redComponent > 0.8)
        #expect(seen[2].blueComponent > 0.8 && seen[3].blueComponent > 0.8)
        let only = try await colors(red, blue, showsOnlyOne: true, at: [(0.9, 0.5)])
        #expect(only[0].redComponent > 0.8, "while F is held")
    }

    @Test("F counts for as long as it is held, and not while somebody types")
    func held() throws {
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 200, height: 100), styleMask: [.titled],
            backing: .buffered, defer: false)
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        let place = HeldKey.Place()
        var heard: [Bool] = []
        (place.key, place.change) = ("f", { heard.append($0) })
        window.contentView?.addSubview(field)
        window.contentView?.addSubview(place)
        defer { place.removeFromSuperview() }
        func event(_ type: NSEvent.EventType, _ text: String = "f", _ keys: NSEvent.ModifierFlags = [])
            -> NSEvent
        {
            .keyEvent(
                with: type, location: .zero, modifierFlags: keys, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: 3)!
        }
        #expect(place.takes(event(.keyDown)) && place.takes(event(.keyDown)) && heard == [true])
        #expect(place.takes(event(.keyUp)) && heard == [true, false])
        #expect(!place.takes(event(.keyDown, "g")))
        #expect(!place.takes(event(.keyDown, "f", .command)), "that looks for something")
        window.makeFirstResponder(field)
        #expect(!place.takes(event(.keyDown)) && !place.takes(event(.keyUp)) && heard.count == 2)

        window.makeFirstResponder(nil)
        #expect(place.takes(event(.keyDown)))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(heard.last == false, "another window hears when it is let go")
    }
}
