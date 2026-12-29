import AppKit
import SwiftUI
import Testing

@testable import BullpenScreens

private let folder = ProcessInfo.processInfo.environment["BULLPEN_SCREENSHOTS"]

/// Draws every screen into a file, without a window on the desktop: `BULLPEN_SCREENSHOTS=<folder> make test`.
@Suite("Screenshots", .serialized, .enabled(if: folder != nil)) @MainActor
struct ScreenshotTests {
    private func draw(
        _ name: String, _ queue: Queue, isDark: Bool, size: CGSize = .init(width: 1360, height: 880)
    ) async throws {
        let view = NSHostingView(
            rootView: MainWindow(queue: queue).environment(\.colorScheme, isDark ? .dark : .light))
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.contentView = view
        view.frame = CGRect(origin: .zero, size: size)
        for _ in 0..<15 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: try #require(folder)).appending(path: "\(name).png"))
    }

    @Test("Every screen", arguments: [true, false])
    func screens(isDark: Bool) async throws {
        let look = isDark ? "dark" : "light"
        let target = URL(filePath: try #require(folder))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let pictures = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: pictures) }
        let queue = Queue(try busyQueue(frames: pictures))
        await queue.look()
        try await draw("live-\(look)", queue, isDark: isDark)
        queue.screen = .mac
        await queue.look()
        try await draw("mac-\(look)", queue, isDark: isDark)
        let empty = Queue(PretendService())
        await empty.look()
        try await draw("empty-\(look)", empty, isDark: isDark)
        let gone = PretendService()
        gone.state.withLock { $0.unreachable = .notRunning }
        let alone = Queue(gone)
        await alone.look()
        try await draw("no-service-\(look)", alone, isDark: isDark)
    }

    @Test("What a screen reader says, in its order")
    func spoken() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        // SwiftUI only prepares this once somebody wants to hear it.
        let set = Selector(("accessibilitySetValue:forAttribute:"))
        _ = (app as NSObject).perform(
            set, with: true as NSNumber, with: "AXEnhancedUserInterface" as NSString)
        let queue = Queue(try busyQueue())
        for screen in Queue.Screen.allCases {
            queue.screen = screen
            await queue.look()
            let view = NSHostingView(rootView: MainWindow(queue: queue))
            let window = NSWindow(
                contentRect: CGRect(x: -9000, y: -9000, width: 1360, height: 880), styleMask: [.borderless],
                backing: .buffered, defer: false)
            window.contentView = view
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            for _ in 0..<8 {
                view.layoutSubtreeIfNeeded()
                _ = view.accessibilityChildren()
                try await Task.sleep(for: .milliseconds(100))
            }
            let lines = Self.lines(of: view)
            #expect(lines.count > 20)
            try Data(lines.joined(separator: "\n").utf8).write(
                to: URL(filePath: try #require(folder)).appending(path: "\(screen.rawValue)-spoken.txt"))
        }
    }

    private static func lines(of view: NSObject, depth: Int = 0) -> [String] {
        func ask(_ name: String) -> Any? {
            let question = Selector((name))
            return view.responds(to: question) ? view.perform(question)?.takeUnretainedValue() : nil
        }
        let words = ["Role", "Label", "Value", "ValueDescription"].compactMap { ask("accessibility\($0)") }
            .map { "\($0)" }
            .filter { !$0.isEmpty }
        let children = (ask("accessibilityChildren") as? [NSObject] ?? []).prefix(500)
        return [String(repeating: "  ", count: depth) + words.joined(separator: " | ")]
            + (depth < 30 ? children.flatMap { lines(of: $0, depth: depth + 1) } : [])
    }

    @Test("The icon of the app")
    func icon() throws {
        let icon = ZStack {
            RoundedRectangle(cornerRadius: 185, style: .continuous).fill(Color.hex(0x0f2a20))
            Mark().scaleEffect(20).environment(\.palette, .dark)
        }
        .frame(width: 824, height: 824).frame(width: 1024, height: 1024)
        let image = try #require(ImageRenderer(content: icon).cgImage)
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: try #require(folder)).appending(path: "icon.png"))
    }
}
