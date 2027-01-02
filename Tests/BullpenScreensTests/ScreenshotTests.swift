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
        _ name: String, _ queue: Queue, isDark: Bool, size: CGSize = .init(width: 1360, height: 880),
        after seconds: Double = 1.5
    ) async throws {
        try await draw(
            name, MainWindow(queue: queue).modifier(WindowFrame()), isDark: isDark, size: size,
            after: seconds)
    }

    private func draw(
        _ name: String, _ content: some View, isDark: Bool, size: CGSize, after seconds: Double = 1.5
    ) async throws {
        let view = NSHostingView(rootView: content.environment(\.colorScheme, isDark ? .dark : .light))
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.contentView = view
        view.frame = CGRect(origin: .zero, size: size)
        Self.startScreenReader()
        for _ in 0..<Int(seconds * 10) {
            view.layoutSubtreeIfNeeded()
            _ = view.accessibilityChildren()
            try await Task.sleep(for: .milliseconds(100))
        }
        let nameless = Self.nameless(Self.lines(of: view))
        #expect(nameless.isEmpty, "\(name) has a control without a name")
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: try #require(folder)).appending(path: "\(name).png"))
    }

    /// SwiftUI only prepares what a screen reader says once somebody wants to hear it.
    private static func startScreenReader() {
        let set = Selector(("accessibilitySetValue:forAttribute:"))
        _ = (NSApplication.shared as NSObject).perform(
            set, with: true as NSNumber, with: "AXEnhancedUserInterface" as NSString)
    }

    @Test("Every screen", arguments: [true, false])
    func screens(isDark: Bool) async throws {
        let look = isDark ? "dark" : "light"
        let target = URL(filePath: try #require(folder))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // This path is on one of the screens, so it is short and names nobody. Every run has its own.
        let project = URL(filePath: "/tmp/bullpen-\(getpid())")
        try? FileManager.default.removeItem(at: project)
        let pictures = project.appending(path: "opening/frames")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let service = try busyQueue(frames: pictures, isComplete: true)
        service.state.withLock { $0.plugins = [PretendService.sample] }
        // As in a downloaded copy.
        let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = try #require(
            InstalledRelease(with: folder.appending(path: "Bullpen.app/Contents/Helpers/bullpen").path))
        let link = CommandLink(to: copy, user: folder)
        let queue = Queue(service, setup: Setup(PretendSetup(isInstalled: true, command: link)))
        await queue.look()
        try await draw("live-\(look)", queue, isDark: isDark)
        try await draw(
            "loading-\(look)", LiveLoading().modifier(Looks()), isDark: isDark,
            size: CGSize(width: 1360, height: 800))
        for isSheet in [false, true] {
            try await draw(
                "loading-\(isSheet ? "sheet" : "frames")-\(look)",
                FramesLoading(isSheet: isSheet) { Text("Opening shot").font(Font.text(19, .semibold)) }
                    .frame(width: 1360, height: 800, alignment: .topLeading).clipped().modifier(Looks()),
                isDark: isDark, size: CGSize(width: 1360, height: 800))
        }
        let scripted = try busyQueue(frames: pictures)
        scripted.state.withLock {
            $0.status = .init(rendering: [scriptTurn(.rendering)], line: [], ended: [])
            $0.details = [JobID(21): .init()]
        }
        let turn = Queue(scripted)
        await turn.look()
        try await draw("live-turn-\(look)", turn, isDark: isDark)
        scripted.state.withLock {
            var still = pretendJob(21, "Still life", .finished) { _ in }
            still.addedAt = Date(timeIntervalSinceNow: -960)
            (still.startedAt, still.endedAt, still.took) = (still.addedAt + 420, still.addedAt + 438, 18)
            (still.framesDone, still.framesTotal) = (1, 1)
            still.command = ["blender", "-b", "/projects/still.blend", "-f", "1"]
            $0.status = .init(rendering: [], line: [], ended: [still])
            $0.details[JobID(21)]?.filesChanged = [
                FileChange(file: "/projects/still.blend", savedAt: still.addedAt + 300)
            ]
        }
        let changed = Queue(scripted)
        await changed.look()
        changed.pick(JobID(21))
        await changed.look()
        try await draw("live-changed-\(look)", changed, isDark: isDark)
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
        service.state.withLock { $0.details[JobID(14)]?.scene?.changedAt = Date().addingTimeInterval(-600) }
        await queue.look()
        try await draw("review-changed-\(look)", queue, isDark: isDark)
        service.state.withLock { $0.details[JobID(14)]?.scene?.changedAt = nil }
        queue.pick(try #require(queue.requests.first))
        await queue.look()
        try await draw("request-\(look)", queue, isDark: isDark)
        queue.screen = .mac
        await queue.look()
        try await draw("mac-\(look)", queue, isDark: isDark)
        let covers = try (0..<4).map { number in
            let file = pictures.appending(path: "older-\(number).png")
            try drawLandscape(hue: 0.3 + Double(number) / 5, at: 0.15 + Double(number) / 4, to: file)
            return file.path(percentEncoded: false)
        }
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
                    $0.latestFrame = .init(
                        frame: 240, file: covers[number % 4], seconds: 60, at: $0.endedAt!)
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
        // Many large pictures to read.
        try await draw("sheet-\(look)", queue, isDark: isDark, after: 12)
        UserDefaults.standard.register(defaults: ["contactSheet": false])
        let one = pictures.appending(path: "before.png")
        try drawLandscape(hue: 0.3, at: 0.4, width: 3840, to: one)
        let two = [one.path(percentEncoded: false)] + queue.frames.all.suffix(1).compactMap(\.file)
        if two.count == 2 {
            func side(_ file: String, _ title: String) -> CompareView.Side {
                .init(key: .init(path: file, at: Pictures.saved(file), side: 2400), title: title)
            }
            try await draw(
                "compare-\(look)",
                CompareView(
                    one: side(two[0], "Replaced today at 4:40 AM"),
                    other: side(two[1], "This one, today at 11:36 AM"),
                    wipe: .constant(0.427), zoomer: Zoomer()
                ).modifier(Looks()), isDark: isDark, size: CGSize(width: 1000, height: 563))
        }
        if let job = queue.shown, let file = queue.frames.current?.file {
            var job = job
            job.folder = (file as NSString).deletingLastPathComponent
            job.latestFrame = .init(frame: 96, file: file, seconds: 72, at: Date())
            let export = VideoExporting(job)
            (export.lines[1].isOn, export.lines[2].isOn) = (true, true)
            // The job goes on, so the rest is missing.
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
        (queue.draft.command, queue.draft.priority) = ("./render.sh", .automatic)
        queue.draft.then = "done.sh {state} {folder}"
        try await draw("new-ending-\(look)", queue, isDark: isDark)
        queue.screen = .settings
        await queue.look()
        let guide = AgentGuide(
            home: BullpenHome(environment: ["BULLPEN_HOME": folder.appending(path: "home").path]),
            user: folder)
        try guide.turnOn(.claudeCode)
        try await draw(
            "settings-\(look)",
            MainWindow(queue: queue).environment(\.agentGuide, guide).modifier(WindowFrame()),
            isDark: isDark,
            size: CGSize(width: 1360, height: 880))
        try await draw(
            "guide-\(look)",
            GuideSheet(
                ask: .init(agent: .codex, turnsOn: true, state: .off),
                file: "~/.agents/skills/bullpen/SKILL.md"
            ) { _ in }.modifier(Looks()), isDark: isDark, size: CGSize(width: 640, height: 580))
        // The box that a downloaded copy has, before and after somebody turns it on.
        try await draw(
            "terminal-off-\(look)",
            CommandLineBox(link: link).frame(width: 440).padding(20).modifier(Looks()),
            isDark: isDark, size: CGSize(width: 480, height: 260))
        try link.turnOn()
        try await draw(
            "terminal-on-\(look)",
            CommandLineBox(link: link, missing: "echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.zshrc")
                .frame(width: 440).padding(20).modifier(Looks()),
            isDark: isDark, size: CGSize(width: 480, height: 260))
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
        try await draw(
            "parts-\(look)",
            PartsSheet(frames: queue.frames.all.filter { [71, 84, 91].contains($0.frame) }).modifier(Looks()),
            isDark: isDark,
            size: CGSize(width: 1200, height: 620))
        let black = try #require(
            CGContext(
                data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        black.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        black.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
        let picture = Pictures.Picture(
            image: try #require(black.makeImage()), width: 160, height: 90, bytes: nil)
        // Loading, impossible to open, and black, at the size of the strip and of the sheet.
        try await draw(
            "small-\(look)",
            VStack(spacing: 12) {
                ForEach([92.0, 140], id: \.self) { width in
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { state in
                            SmallPicture(picture: state == 2 ? picture : nil, isGone: state == 1, fills: true)
                                .frame(width: width, height: width * 9 / 16).background(Color.hex(0x101111))
                        }
                    }
                }
            }.padding(20).modifier(Looks()), isDark: isDark, size: CGSize(width: 480, height: 200))
        let first = PretendService()
        first.state.withLock { $0.updates.looksDaily = false }
        // New here, so nothing is turned on yet.
        try link.turnOff()
        let empty = Queue(first, setup: Setup(PretendSetup(isInstalled: true, command: link)))
        await empty.look()
        try await draw("empty-\(look)", empty, isDark: isDark)
        let gone = PretendService()
        gone.state.withLock { $0.unreachable = .notRunning }
        let alone = Queue(gone, setup: Setup(PretendSetup(hasPrograms: false)))
        await alone.look()
        try await draw("no-service-\(look)", alone, isDark: isDark)
        for (name, parts) in PretendSetup.states {
            let fresh = Queue(gone, setup: Setup(parts))
            await fresh.look()
            if parts.problem != nil {
                fresh.setup.start()
                await fresh.setup.wait()
            }
            try await draw("setup-\(name)-\(look)", fresh, isDark: isDark)
        }
    }

    @Test("A form filled in from an earlier job, also with the longest texts", arguments: [true, false])
    func submitAgain(isDark: Bool) async throws {
        let look = isDark ? "dark" : "light"
        let target = URL(filePath: try #require(folder))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let pictures = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: pictures) }
        let service = try busyQueue(frames: pictures)
        let home = NSHomeDirectory()
        service.state.withLock { state in
            state.status.ended[0].note = "Keep the teal, soften the shadow."
            state.status.ended[0].folder = home + "/Movies/opening/tests_v007"
            state.again.command[2] = home + "/Movies/opening/opening.blend"
            state.again.directory = home + "/Movies/opening"
            state.again.options.frames = "1-8"
            (state.again.options.to, state.again.nextFolder) = (
                home + "/Movies/opening/tests_v007", home + "/Movies/opening/tests_v008"
            )
        }
        let queue = Queue(service)
        await queue.look()
        queue.pick(JobID(11))
        await queue.look()
        try await draw("ended-\(look)", queue, isDark: isDark)
        await queue.submitAgain(JobID(11))
        try await draw("new-again-\(look)", queue, isDark: isDark)
        let long = String(repeating: "Opening shot over the harbor at night, second version ", count: 4)
        service.state.withLock { state in
            state.status.ended[0].name = String(long.prefix(200))
            state.status.ended[0].note = String(repeating: long, count: 40)
            state.again.options.name = state.status.ended[0].name
            state.again.variables = (1...20).map { "RENDER_FARM_LICENSE_SERVER_\($0)" }
            state.again.command = ["/opt/render.sh", "{frame}", "{into}", long]
            (state.again.options.memory, state.again.waitsFor) = ("18GB", [JobID(12), JobID(13), JobID(14)])
            state.again.nextFolder = home + "/" + long.replacing(" ", with: "_") + "/tests_v008"
            state.again.options.copyTo = "/Volumes/Backup/tests_v007"
            state.again.nextCopies = "/Volumes/Backup/tests_v008"
        }
        queue.screen = .live
        await queue.look()
        try await draw("ended-long-\(look)", queue, isDark: isDark)
        await queue.submitAgain(JobID(11))
        // As narrow as the window gets.
        try await draw(
            "new-again-long-\(look)", queue, isDark: isDark, size: .init(width: 1120, height: 1000))
    }

    @Test("The note of a job in each of its states", arguments: [true, false])
    func notes(isDark: Bool) async throws {
        let look = isDark ? "dark" : "light"
        let target = URL(filePath: try #require(folder))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let pictures = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: pictures) }
        let service = try busyQueue(frames: pictures)
        service.state.withLock { $0.status.ended[0].note = "Keep the teal, soften the shadow." }
        let (queue, job) = (Queue(service), JobID(11))
        queue.noteDelay = .seconds(600)
        func state(_ name: String) async throws {
            try await draw("note-\(name)-\(look)", queue, isDark: isDark)
        }
        await queue.look()
        queue.pick(job)
        await queue.look()
        queue.type(note: "Keep the teal, soften the shadow more.", on: job)
        await queue.saveNote(of: job)
        try await state("saved")
        service.state.withLock {
            $0.status.ended[0].note = "Frame 8 is the one to send.\nThe others are tests."
        }
        queue.type(note: "Keep the teal.", on: job)
        await queue.saveNote(of: job)
        try await state("changed")
        let long = String(repeating: "Opening_shot_over_the_harbor_at_night soften the shadow\n", count: 150)
        service.state.withLock { $0.status.ended[0].note = long }
        await queue.look()
        try await state("changed-long")
        await queue.keepMyNote(on: job)
        queue.type(note: long + long, on: job)
        service.state.withLock {
            $0.refusal = Problem(
                .badRequest, "A note can have up to 10,000 characters. Name a file with the rest")
        }
        await queue.saveNote(of: job)
        try await state("refused")
        service.state.withLock { $0.refusal = nil }
        queue.pick(JobID(14))
        await queue.look()
        try await state("review")
    }

    @Test("Tests with their images", arguments: [true, false])
    func images(isDark: Bool) async throws {
        let look = isDark ? "dark" : "light"
        let target = URL(filePath: try #require(folder))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // This path is on the screens, so it is short and names nobody. Every run has its own.
        let project = URL(filePath: "/tmp/still-\(getpid())")
        defer { try? FileManager.default.removeItem(at: project) }
        let service = try testQueue(images: project.appending(path: "tests"))
        func show(_ job: Int) async -> Queue {
            let queue = Queue(service)
            queue.pick(JobID(job))
            await queue.look()
            return queue
        }
        let tests = await show(42)
        try await draw("image-\(look)", tests, isDark: isDark)
        tests.tests.choose(JobID(40))
        await tests.look()
        try await draw("image-replaced-\(look)", tests, isDark: isDark)
        tests.tests.choose(JobID(42))
        tests.tests.compare()
        tests.tests.wipe = 0.61
        try await draw("image-compare-\(look)", tests, isDark: isDark)
        tests.tests.zoomer.set(1)
        tests.tests.zoomer.look(at: UnitPoint(x: 0.6, y: 0.55))
        try await draw("image-compare-100-\(look)", tests, isDark: isDark)
        tests.tests.zoomer.reset()
        tests.tests.isFull = true
        try await draw("image-compare-full-\(look)", tests, isDark: isDark)
        tests.tests.choose(JobID(36))
        try await draw("image-compare-apart-\(look)", tests, isDark: isDark)
        tests.tests.stopComparing()
        try await draw("image-full-\(look)", tests, isDark: isDark)
        try await draw("image-upright-\(look)", await show(28), isDark: isDark)
        try await draw("image-none-\(look)", await show(27), isDark: isDark)
        // Two jobs saved their only frame to the same file, and a third one failed before its scene was read.
        let file = project.appending(path: "still.png")
        try drawStillLife(warm: 1, isTeal: true, size: (1920, 1080), to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -120)],
            ofItemAtPath: file.path(percentEncoded: false))
        let replaced = try busyQueue(frames: project)
        replaced.state.withLock { state in
            var jobs = [(42, 2.0), (41, 12.0)].map { number, minutes in
                pretendJob(number, "Still life", .finished) {
                    ($0.framesDone, $0.framesTotal) = (1, 1)
                    $0.endedAt = Date(timeIntervalSinceNow: -60 * minutes)
                    $0.latestFrame = .init(
                        frame: 1, file: file.path(percentEncoded: false), seconds: 24, at: $0.endedAt!)
                }
            }
            jobs.append(
                pretendJob(40, "Opening shot", .failed) {
                    ($0.awaitsScene, $0.endedAt) = (true, Date(timeIntervalSinceNow: -60 * 30))
                    $0.reason = "Blender can't open the scene"
                })
            state.status = .init(rendering: [], line: [], ended: jobs)
            state.details = Dictionary(uniqueKeysWithValues: jobs.map { ($0.job, .init()) })
        }
        let same = Queue(replaced)
        await same.look()
        same.pick(JobID(42))
        await same.look()
        same.tests.choose(JobID(41))
        try await draw("frame-replaced-\(look)", same, isDark: isDark)
        same.tests.choose(JobID(42))
        same.tests.compare()
        try await draw("frame-replaced-compare-\(look)", same, isDark: isDark)
        same.pick(JobID(40))
        await same.look()
        try await draw("scene-unread-\(look)", same, isDark: isDark)
    }

    @Test("Every question that macOS asks for the app", arguments: [true, false])
    func questions(isDark: Bool) throws {
        let target = URL(filePath: try #require(folder))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        func update(_ name: String, at looked: Date? = nil) -> Question {
            var report = UpdatesTests.states.first { $0.name == name }!.report
            report.lookedAt = looked
            return Question(UpdateWords(report))
        }
        let questions: [(String, Question)] = [
            (
                "cancel",
                .init(cancelling: "Opening shot", Wording.lossOfCancelling(UpdatesTests.render) ?? "")
            ),
            ("remove-one", .init(removing: "Rain study")),
            ("quit-note", .init(quittingWithNotesOn: [JobID(12)])),
            ("remove-many", .init(removing: 14, olderThan: 30)),
            ("update-newest", update("newest", at: Date())), ("update-available", update("available")),
            ("update-source", update("source")),
            ("update-offline", .init(noUpdateCheck: "GitHub can't be reached.")),
        ]
        for (name, question) in questions {
            let alert = question.alert
            alert.window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            alert.icon = NSImage(cgImage: try Self.icon(), size: NSSize(width: 64, height: 64))
            alert.layout()
            let view = try #require(alert.window.contentView)
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            // macOS draws the ground of the window apart from what is on it.
            let ground = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: ground)
            NSColor(white: isDark ? 0.17 : 0.96, alpha: 1).setFill()
            NSBezierPath(roundedRect: view.bounds, xRadius: 26, yRadius: 26).fill()
            bitmap.draw(
                in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false,
                hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            let data = try #require(ground.representation(using: .png, properties: [:]))
            try data.write(to: target.appending(path: "question-\(name)-\(isDark ? "dark" : "light").png"))
        }
    }

    @Test("What a screen reader says, in its order")
    func spoken() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Self.startScreenReader()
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
            #expect(Self.nameless(lines).isEmpty, "\(screen)")
            // The heading says whose note it is, also for whoever only hears it.
            if screen == .live { #expect(lines.contains { $0.contains("Note on job 12") }) }
            try Data(lines.joined(separator: "\n").utf8).write(
                to: URL(filePath: try #require(folder)).appending(path: "\(screen.rawValue)-spoken.txt"))
        }
    }

    /// Controls that a screen reader could only call "button" or "text field". The arrows of a scroll bar are none of ours.
    private static func nameless(_ lines: [String]) -> [String] {
        let isInScrollBar = lines.indices.map { index in
            let depth = lines[index].prefix { $0 == " " }.count
            let parent = lines[..<index].last { $0.prefix { $0 == " " }.count < depth }
            return parent?.contains("AXScrollBar") == true
        }
        let controls = [
            "AXButton", "AXMenuButton", "AXPopUpButton", "AXRadioButton", "AXTextField", "AXCheckBox",
            "AXSlider", "AXUnknown",
        ]
        return zip(lines, isInScrollBar).filter { line, isArrow in
            !isArrow && controls.contains { line.trimmingCharacters(in: .whitespaces).hasPrefix($0) }
                && !line.contains("Label=") && !line.contains("Title=")
        }.map(\.0)
    }

    private static func lines(of view: NSObject, depth: Int = 0) -> [String] {
        func ask(_ name: String) -> Any? {
            let question = Selector((name))
            return view.responds(to: question) ? view.perform(question)?.takeUnretainedValue() : nil
        }
        let words = ["Role", "Label", "Title", "Value", "ValueDescription", "PlaceholderValue", "Help"]
            .compactMap { name -> String? in
                guard let found = ask("accessibility\(name)") else { return nil }
                let text = (found as? NSAttributedString)?.string ?? "\(found)"
                return text.isEmpty || name == "Role" ? text : "\(name)=\(text)"
            }
            .filter { !$0.isEmpty }
        let children = (ask("accessibilityChildren") as? [NSObject] ?? []).prefix(500)
        return [String(repeating: "  ", count: depth) + words.joined(separator: " | ")]
            + (depth < 30 ? children.flatMap { lines(of: $0, depth: depth + 1) } : [])
    }

    @Test("The icon of the app")
    func icon() throws {
        let data = try #require(
            NSBitmapImageRep(cgImage: Self.icon()).representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: try #require(folder)).appending(path: "icon.png"))
    }

    private static func icon() throws -> CGImage {
        let icon = ZStack {
            RoundedRectangle(cornerRadius: 185, style: .continuous).fill(Color.hex(0x0f2a20))
            Mark().scaleEffect(20).environment(\.palette, .dark)
        }
        .frame(width: 824, height: 824).frame(width: 1024, height: 1024)
        return try #require(ImageRenderer(content: icon).cgImage)
    }
}

/// The edge and the three buttons that macOS gives a window.
private struct WindowFrame: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                HStack(spacing: 9) {
                    ForEach([0xff5f57, 0xfebc2e, 0x28c840] as [UInt32], id: \.self) {
                        Circle().fill(Color.hex($0)).frame(width: 14, height: 14)
                    }
                }
                .padding(17)
            }
            .clipShape(.rect(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(scheme == .dark ? .white.opacity(0.2) : .black.opacity(0.2))
            }
    }
}

/// The parts that repeat on many screens, with their names.
private struct PartsSheet: View {
    /// One that is marked, one that is slow, and one with both a mark and a flag.
    let frames: [FramesAsk.Frame]
    @Environment(\.palette) private var palette

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 28, verticalSpacing: 26) {
            GridRow {
                part("Mark", "Home plate with the seam of a ball. On a light ground it lies on green") {
                    HStack(spacing: 18) {
                        Mark().scaleEffect(2.6).frame(width: 60, height: 60)
                        Mark().frame(width: 28, height: 28)
                        Mark(isTemplate: true).frame(width: 18, height: 18).padding(6)
                            .background(Color.hex(0xd3d5d3), in: .rect(cornerRadius: 4))
                    }
                }
                part("Flaps", "Numbers on a scoreboard. Red is the part that renders now") {
                    HStack(spacing: 4) {
                        Flap(text: "1:18", width: 58)
                        Flap(text: "1:12", width: 58)
                        Flap(text: "1:19", width: 58, isLit: true)
                        Flap(text: "", width: 58)
                    }
                }
                part("Seam and ball", "How far a job is. Red is finished, and the ball is where it renders") {
                    VStack(spacing: 14) {
                        Seam(part: 0.4)
                        Seam(part: 0.9)
                    }
                }
            }
            GridRow {
                part("Lights", "Always with a word beside them") {
                    VStack(alignment: .leading, spacing: 8) {
                        light(.good, "Passed, connected, up to date")
                        light(.look, "Needs a look, or waits for you")
                        light(.flagged, "A check has found something")
                        light(.off, "Not checked")
                    }
                }
                part("Buttons", "The filled one is the main one, or the chosen one of several") {
                    HStack(spacing: 8) {
                        Button("Approve and render the rest") {}.buttonStyle(PlainButton(isOn: true))
                        Button("Pause") {}.buttonStyle(PlainButton())
                        Button("Resume") {}.buttonStyle(PlainButton()).disabled(true)
                    }
                }
                part("Chip", "Something about a job that nobody would expect") {
                    Chip(text: "Re-rendering 2 frames")
                }
            }
            GridRow {
                part("Frames in the contact sheet", "The number and the render time stand below") {
                    HStack(spacing: 10) {
                        ForEach(frames, id: \.frame) { frame in
                            SheetFrame(
                                frame: frame, isPicked: false, side: 400, look: nil, mark: {}, open: {}
                            ).frame(width: 104)
                        }
                    }
                }
                part("Loading", "Appears after a moment, as large as what comes") {
                    VStack(alignment: .leading, spacing: 10) {
                        Skeleton(width: 210)
                        Skeleton(width: 150)
                        WarmingUp(words: "Reading the frames")
                    }
                }
                part("Rows", "A name and its value. What can't be read has no row") {
                    VStack(spacing: 0) {
                        Row("Average", "1:15 per frame")
                        Row("Slowest", "3:27, frame 84", isPointedOut: true)
                    }
                }
            }
        }
        .padding(28).frame(width: 1200, height: 620)
        .font(.body13).foregroundStyle(palette.text).background { Stripes() }
    }

    private func part(_ name: String, _ words: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.text(15, .semibold))
                Text(words).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.box)
    }
    private func light(_ kind: Light.Kind, _ words: String) -> some View {
        HStack(spacing: 8) {
            Light(kind: kind)
            Text(words)
        }
    }
}
