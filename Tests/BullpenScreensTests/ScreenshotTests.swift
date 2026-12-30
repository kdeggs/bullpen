import AppKit
import BullpenCore
import BullpenProtocol
import BullpenSetup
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
        try await draw(name, MainWindow(queue: queue), isDark: isDark, size: size)
    }

    private func draw(_ name: String, _ content: some View, isDark: Bool, size: CGSize) async throws {
        let view = NSHostingView(rootView: content.environment(\.colorScheme, isDark ? .dark : .light))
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
        let service = try busyQueue(frames: pictures)
        service.state.withLock { $0.plugins = [PretendService.sample] }
        let queue = Queue(service)
        await queue.look()
        try await draw("live-\(look)", queue, isDark: isDark)
        try await draw(
            "loading-\(look)", LiveLoading().modifier(Looks()), isDark: isDark,
            size: CGSize(width: 1360, height: 800))
        for isSheet in [false, true] {
            try await draw(
                "loading-\(isSheet ? "sheet" : "frames")-\(look)",
                FramesLoading(isSheet: isSheet) { Text("Opening shot").font(Font.text(19, .semibold)) }
                    .modifier(Looks()),
                isDark: isDark, size: CGSize(width: 1360, height: 800))
        }
        // More than one at a time.
        let several = try busyQueue(frames: pictures)
        try several.state.withLock { state in
            for (number, name, done) in [(41, "Closing shot", 61), (42, "Export", 118)] {
                var job = try pretendJob(number, name, .rendering) { _ in }
                (job.framesTotal, job.framesDone) = (120, done)
                (job.program, job.latestFrame) = ("Blender 5.2.3", state.status.rendering.first?.latestFrame)
                job.timeLeft = TimeLeft(leastSeconds: 600, mostSeconds: 840, basedOn: .recentFrames)
                state.status.rendering.append(job)
            }
        }
        let busy = Queue(several)
        await busy.look()
        try await draw(
            "menu-several-\(look)", MenuContent(queue: busy) {}.modifier(Looks()).frame(width: 380),
            isDark: isDark, size: CGSize(width: 380, height: 720))
        try await draw(
            "menu-\(look)", MenuPanel(queue: queue) {}.frame(maxHeight: .infinity, alignment: .top),
            isDark: isDark,
            size: CGSize(width: 380, height: 760))
        queue.pick(try #require(queue.approvals.first).job)
        await queue.look()
        try await draw("review-\(look)", queue, isDark: isDark)
        queue.pick(try #require(queue.requests.first))
        await queue.look()
        try await draw("request-\(look)", queue, isDark: isDark)
        queue.screen = .mac
        await queue.look()
        try await draw("mac-\(look)", queue, isDark: isDark)
        service.state.withLock { state in
            state.older = (1...14).map { number in
                pretendJob(
                    100 - number, ["Harbor flyover", "Rain study", "Title card", "Credits"][number % 4],
                    number % 5 == 0 ? .failed : number % 4 == 0 ? .cancelled : .finished
                ) {
                    ($0.framesDone, $0.framesTotal) = (number % 5 == 0 ? 31 : 240, 240)
                    ($0.secondsPerFrame, $0.submittedBy) = (
                        Double(40 + number * 7), number % 3 == 0 ? "Codex" : "You"
                    )
                    $0.endedAt = Date().addingTimeInterval(-Double(number / 3 + 1) * 86400)
                    if $0.state == .failed { $0.reason = "Frames 32-40 failed" }
                }
            }
        }
        queue.screen = .history
        await queue.look()
        try await draw("history-\(look)", queue, isDark: isDark)
        queue.screen = .live
        queue.search = "o"
        await queue.find()
        try await draw("find-\(look)", queue, isDark: isDark)
        queue.search = ""
        try await draw(
            "log-short-\(look)",
            LogSheet(job: try #require(queue.rendering.first), queue: queue).modifier(Looks()),
            isDark: isDark, size: CGSize(width: 720, height: 560))
        service.state.withLock { $0.frameLines = Array(3...3000) }
        try await draw(
            "log-\(look)", LogSheet(job: try #require(queue.rendering.first), queue: queue).modifier(Looks()),
            isDark: isDark, size: CGSize(width: 720, height: 560))
        queue.pick(JobID(12))
        try await draw(
            "old-frames-\(look)", OldFrames(queue: queue) {}.modifier(Looks()), isDark: isDark,
            size: CGSize(width: 720, height: 540))
        queue.screen = .frames
        await queue.look()
        queue.frames.pick(91)
        try await draw("frames-\(look)", queue, isDark: isDark)
        // Only for this run. Nothing is saved.
        UserDefaults.standard.register(defaults: ["contactSheet": true])
        try await draw("sheet-\(look)", queue, isDark: isDark)
        UserDefaults.standard.register(defaults: ["contactSheet": false])
        let two = queue.frames.all.suffix(2).compactMap(\.file)
        if two.count == 2 {
            func side(_ file: String, _ title: String) -> (key: Pictures.Key, title: String) {
                (.init(path: file, at: Pictures.saved(file), side: 2400), title)
            }
            try await draw(
                "compare-\(look)",
                CompareView(
                    one: side(two[0], "Replaced today at 4:40 AM"),
                    other: side(two[1], "This one, today at 11:36 AM"),
                    wipe: .constant(0.46)
                ).modifier(Looks()), isDark: isDark, size: CGSize(width: 1000, height: 563))
        }
        if let job = queue.shown, let file = queue.frames.current?.file {
            var job = job
            job.folder = (file as NSString).deletingLastPathComponent
            job.latestFrame = .init(frame: 96, file: file, seconds: 72, at: Date())
            let export = VideoExporting(job)
            (export.lines[1].isOn, export.lines[2].isOn) = (true, true)
            // The pictures of this test are few, so the rest is missing.
            await export.lookAtFrames()
            (export.name, export.target) = ("opening", "~/Movies/opening")
            try await draw(
                "export-\(look)", ExportScreen(export: export) {}.modifier(Looks()), isDark: isDark,
                size: CGSize(width: 1360, height: 980))
        }
        queue.screen = .new
        await queue.look()
        (queue.draft.scene, queue.draft.frames) = ("~/Movies/shot07.blend", "1-240")
        (queue.draft.testFrames, queue.draft.folder) = ("1, 120, 240", "~/Movies/shot07/frames")
        try await draw("new-\(look)", queue, isDark: isDark)
        queue.draft.further.memory = "18GB"
        try await draw("new-further-\(look)", queue, isDark: isDark)
        queue.draft.further = JobOptions()
        (queue.draft.source, queue.draft.priority) = (.command, .manual)
        try await draw("new-command-\(look)", queue, isDark: isDark)
        (queue.draft.command, queue.draft.directory) = ("sampler shot07.json", "~/Movies/shot07")
        try await draw("new-plugin-\(look)", queue, isDark: isDark)
        queue.screen = .settings
        await queue.look()
        let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let guide = AgentGuide(
            home: BullpenHome(environment: ["BULLPEN_HOME": folder.appending(path: "home").path]),
            user: folder)
        try guide.turnOn(.claudeCode)
        try await draw(
            "settings-\(look)", MainWindow(queue: queue).environment(\.agentGuide, guide), isDark: isDark,
            size: CGSize(width: 1360, height: 880))
        try await draw(
            "guide-\(look)",
            GuideSheet(
                ask: .init(agent: .codex, turnsOn: true, state: .off),
                file: "~/.agents/skills/bullpen/SKILL.md"
            ) { _ in }.modifier(Looks()), isDark: isDark, size: CGSize(width: 640, height: 580))
        // Every state of the updates, side by side.
        var boxes: [AnyView] = []
        for (name, report) in UpdatesTests.states {
            let service = PretendService()
            service.state.withLock { state in
                state.updates = report
                state.status.rendering = [UpdatesTests.render]
                state.updates.lookedAt = report.lookedAt.map { _ in Date() }
                if name == "updated" { state.updates.version = Bullpen.version }
                if state.updates.progress != nil { state.updates.progress!.at = Date() }
                if name == "updated" { state.updates.progress!.version = Bullpen.version }
            }
            let queue = Queue(service)
            await queue.look()
            boxes.append(AnyView(UpdatesBox(queue: queue).frame(width: 370)))
        }
        try await draw(
            "updates-\(look)",
            Grid(alignment: .topLeading, horizontalSpacing: 20, verticalSpacing: 20) {
                ForEach(0..<4, id: \.self) { row in
                    GridRow { ForEach(0..<3, id: \.self) { boxes[row * 3 + $0] } }
                }
            }.padding(20).modifier(Looks()), isDark: isDark, size: CGSize(width: 1190, height: 1000))
        let asks = try busyQueue(frames: pictures)
        asks.state.withLock {
            $0.updates = UpdatesTests.report()
            $0.status.requests = [
                ChangeRequest(
                    id: 4, state: .open, kind: .update, job: .noJob, name: "Bullpen 1.1.0", version: "1.1.0",
                    requestedBy: "Codex",
                    why: "The new version can compare two frames, which this shot needs.",
                    at: Date())
            ]
        }
        let asking = Queue(asks)
        await asking.look()
        asking.pick(try #require(asking.requests.first))
        try await draw("update-request-\(look)", asking, isDark: isDark)
        await asking.answer(4, allows: false)
        try await draw(
            "update-menu-\(look)", MenuPanel(queue: asking) {}.frame(maxHeight: .infinity, alignment: .top),
            isDark: isDark, size: CGSize(width: 380, height: 860))
        let first = PretendService()
        first.state.withLock { $0.updates.looksDaily = false }
        let empty = Queue(first)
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
