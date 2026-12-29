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
    private func colors(_ one: Pictures.Key, _ other: Pictures.Key, at places: [(Double, Double)])
        async throws
        -> [NSColor]
    {
        let size = CGSize(width: 480, height: 270)
        let view = NSHostingView(
            rootView: CompareView(one: (one, "One"), other: (other, "Other"), wipe: .constant(0.5)))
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

    @Test("A picture of another shape keeps its shape")
    func shape() async throws {
        let red = try save("red.png", 270, 270, red: 1, blue: 0)
        let blue = try save("blue.png", 480, 270, red: 0, blue: 1)
        let seen = try await colors(red, blue, at: [(0.1, 0.8), (0.4, 0.8), (0.9, 0.8)])
        #expect(seen[0].redComponent < 0.2 && seen[0].blueComponent < 0.2, "nothing is there")
        #expect(seen[1].redComponent > 0.8 && seen[2].blueComponent > 0.8)
    }
}
