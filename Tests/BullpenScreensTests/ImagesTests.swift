import AppKit
import BullpenCore
import BullpenProtocol
import SwiftUI
import Synchronization
import Testing

@testable import BullpenScreens

@Suite("Images of jobs") @MainActor
final class ImagesTests {
    private let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func image() throws -> JobImage {
        let (file, copy) = (folder.appending(path: "look.png"), folder.appending(path: "copy.png"))
        try drawStillLife(warm: 1, isTeal: false, size: (320, 180), to: file)
        try drawStillLife(warm: 1, isTeal: false, size: (160, 90), to: copy)
        let facts = try #require(JobImage.look(at: file.path))
        return JobImage(
            file: file.path, copyFile: copy.path, width: 320, height: 180, at: Date(), bytes: facts.bytes,
            modifiedAt: facts.modifiedAt)
    }

    @Test("The original is shown as long as it is the file that was named, and the small copy after that")
    func file() async throws {
        let image = try image()
        let first = await Pictures.shared.file(of: image, look: nil)
        #expect(first.isOriginal && first.key.path == image.file)
        #expect(first.words(320, 180) == "Original, 320 × 180")

        try drawStillLife(warm: 0, isTeal: true, size: (640, 360), to: URL(filePath: image.file))
        // What was known before doesn't count any more.
        let replaced = await Pictures.shared.file(of: image, look: nil, before: first)
        #expect(replaced.original == .replaced && replaced.key.path == image.copyFile)
        #expect(replaced.words(160, 90) == "Small copy, 160 × 90" && replaced.fate.contains("was replaced"))

        try FileManager.default.removeItem(atPath: image.file)
        let gone = await Pictures.shared.file(of: image, look: nil, before: replaced)
        #expect(gone.original == .gone && gone.key.path == image.copyFile)
    }

    @Test("A file that was saved again is never opened as the original, at any size")
    func savedAgain() async throws {
        let image = try image()
        let original = await Pictures.shared.file(of: image, look: nil)
        var whole = original.key
        whole.side = Pictures.Key.whole
        #expect(await Pictures.shared.picture(whole) != nil)
        try drawStillLife(warm: 0, isTeal: true, size: (640, 360), to: URL(filePath: image.file))
        let later = Date(timeIntervalSinceNow: 5)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: image.file)
        #expect(await Pictures.shared.picture(whole) == nil, "nobody has looked at the file since")
    }

    @Test("A drive that doesn't answer is asked once, however often somebody wants to know")
    func hanging() async throws {
        let (image, drive) = (try image(), DispatchSemaphore(value: 0))
        let asked = Mutex(0)
        let pictures = Pictures { _ in
            asked.withLock { $0 += 1 }
            drive.wait()
            return .same
        }
        async let first = pictures.original(of: image)
        async let second = pictures.original(of: image)
        #expect(await [first, second].allSatisfy { $0 == .unknown })
        #expect(await pictures.original(of: image) == .unknown)
        #expect(asked.withLock { $0 } == 1)
        drive.signal()
        try await Task.sleep(for: .milliseconds(200))
        drive.signal()
        #expect(await pictures.original(of: image) == .same, "it answers again")
        #expect(asked.withLock { $0 } == 2)
    }

    @Test("A single frame that a later job has replaced isn't shown as the result of the earlier one")
    func sameFile() async throws {
        let file = try image().file
        func job(_ id: Int, minutesAgo: Double) -> JobReport {
            pretendJob(id, "Still life", .finished) {
                ($0.framesDone, $0.framesTotal) = (1, 1)
                $0.latestFrame = .init(
                    frame: 1, file: file, seconds: 20, at: Date(timeIntervalSinceNow: -60 * minutesAgo))
            }
        }
        let (new, old) = (job(42, minutesAgo: 0), job(41, minutesAgo: 10))
        let tests = TestSeries()
        tests.take([new, old], for: new, among: [new, old])
        #expect(tests.instead(of: old.job) == "A later job replaced this image")
        #expect(tests.instead(of: new.job) == nil)
        tests.leave(for: nil)
        #expect(tests.instead(of: old.job) == nil)
        // Somebody else may have saved over it, which no job knows about.
        let keys = try [new, old].map { try #require(TestThumbnail.key(of: $0)) }
        #expect(await Pictures.shared.picture(keys[0]) != nil)
        #expect(await Pictures.shared.picture(keys[1]) == nil)
        let small = try [new, old].map { try #require(Thumbnail.key($0)) }
        #expect(await Pictures.shared.picture(small[0]) != nil)
        #expect(await Pictures.shared.picture(small[1]) == nil, "nor in the list")
    }

    @Test("A single frame is the one of its job only with the size and the time that its file had")
    func replacedByStranger() async throws {
        let image = try image()
        let job = pretendJob(42, "Still life", .finished) { $0.framesTotal = 1 }
        func shown(_ bytes: Int64?, _ savedAt: Date?) async -> Bool {
            var frame = JobReport.LatestFrame(frame: 1, file: image.file, seconds: 1, at: Date())
            (frame.bytes, frame.savedAt) = (bytes, savedAt)
            guard let key = Pictures.only(frame, of: job, side: 160) else { return false }
            return await Pictures.shared.picture(key) != nil
        }
        #expect(await shown(image.bytes, image.modifiedAt))
        #expect(await !shown(image.bytes + 1, image.modifiedAt))
        #expect(await !shown(image.bytes, image.modifiedAt.addingTimeInterval(-9)))
        #expect(await shown(nil, nil), "an older service doesn't say it")
    }

    @Test("The tests of one job are never shown with another")
    func others() async throws {
        let service = try testQueue(images: folder)
        service.state.withLock { $0.status.rendering = [] }
        let queue = Queue(service)
        await queue.look()
        #expect(queue.tests.all.count > 1)
        queue.screen = .history
        service.state.withLock { $0.status.rendering = [scriptTurn(.rendering)] }
        await queue.look()
        #expect(queue.shown?.job == JobID(21) && queue.tests.all.isEmpty)
    }

    @Test("A job whose scene can't be read isn't taken for a script without an image")
    func unread() throws {
        let script = try pretendJob(1, "Bake", .failed)
        let blender = pretendJob(2, "Opening", .failed) { $0.awaitsScene = true }
        #expect(script.hasOnlyImages && !blender.hasOnlyImages)
    }

    @Test("A file that is still there and can't be opened doesn't count as shown")
    func unreadable() async throws {
        var image = try image()
        try Data("no image".utf8).write(to: URL(filePath: image.file))
        let facts = try #require(JobImage.look(at: image.file))
        (image.bytes, image.modifiedAt) = facts
        let file = await Pictures.shared.file(of: image, look: nil)
        #expect(!file.isOriginal && file.key.path == image.copyFile && file.fate.contains("can't be opened"))
    }

    @Test("Lists show the small copy, and a sequence shows a frame that came after its image")
    func lists() throws {
        let image = try image()
        var job = scriptTurn(.finished)
        #expect(Thumbnail.key(job) == nil && job.hasOnlyImages)
        job.image = image
        #expect(Thumbnail.key(job)?.path == image.copyFile)

        job.latestFrame = .init(frame: 1, file: "/frame.png", seconds: 1, at: image.at.addingTimeInterval(9))
        job.framesTotal = 1
        #expect(Thumbnail.key(job)?.path == image.copyFile, "its only frame is what the image was made of")
        job.framesTotal = 9
        #expect(Thumbnail.key(job)?.path == "/frame.png")
        job.latestFrame?.at = image.at.addingTimeInterval(-9)
        #expect(Thumbnail.key(job)?.path == image.copyFile)
    }

    @Test("An upright image is shown whole")
    func upright() async throws {
        var image = try image()
        let context = try #require(
            CGContext(
                data: nil, width: 90, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 90, height: 180))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 10, width: 90, height: 160))
        let drawn = try #require(context.makeImage())
        let data = NSBitmapImageRep(cgImage: drawn).representation(using: .png, properties: [:])
        image.copyFile = folder.appending(path: "upright.png").path
        try #require(data).write(to: URL(filePath: image.copyFile))
        let file = ImageFile(image: image, key: ImageFile.small(image), original: .gone)

        let size = CGSize(width: 480, height: 270)
        let view = NSHostingView(
            rootView: ImageView(job: scriptTurn(.finished), image: image, file: file, zoomer: Zoomer()))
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
        func color(_ x: Double, _ y: Double) -> NSColor {
            bitmap.colorAt(x: Int(x * Double(bitmap.pixelsWide)), y: Int(y * Double(bitmap.pixelsHigh)))!
        }
        #expect(color(0.5, 0.02).redComponent > 0.8 && color(0.5, 0.98).redComponent > 0.8, "both ends")
        #expect(color(0.5, 0.5).blueComponent > 0.8 && color(0.2, 0.5).blueComponent < 0.2)
    }

    // MARK: The tests with the same name

    @Test("Another test is shown in place, and the job in the list stays the same")
    func choosing() async throws {
        let service = try testQueue(images: folder)
        let queue = Queue(service)
        queue.pick(JobID(42))
        await queue.look()
        let tests = queue.tests
        #expect(tests.all.map(\.job.number) == Array((31...42).reversed()))
        #expect(tests.marked == JobID(42) && tests.holds == nil)
        func shown() throws -> Int { tests.current(for: try #require(queue.shown)).job.number }

        tests.step(by: -1)
        #expect(try shown() == 42, "there is no newer one")
        tests.step(by: 1)
        tests.step(by: 1)
        #expect(try shown() == 40 && queue.current == JobID(42))
        await queue.look()
        #expect(tests.details[JobID(40)]?.details != nil, "the right column has its details")
        #expect(queue.shown?.job == JobID(42))

        service.state.withLock { $0.status.ended.removeAll { $0.job == JobID(40) } }
        await queue.look()
        #expect(try shown() == 42, "it was removed from the history")
        tests.choose(JobID(39))
        queue.pick(JobID(28))
        #expect(tests.chosen == nil && tests.all.isEmpty, "nothing goes over to another job")
    }

    @Test(
        "The note of an older test can be changed while that one is on screen, and both stay where they are")
    func noteOfOlderTest() async throws {
        let queue = Queue(try testQueue(images: folder))
        queue.pick(JobID(42))
        await queue.look()
        queue.tests.choose(JobID(41))
        for _ in 0..<2 {
            await queue.look()
            #expect(queue.notes[JobID(41)]?.text == "Light is right. Try the ball in teal.")
            #expect(queue.notes[JobID(42)] != nil, "its box doesn't come and go")
        }
        queue.pick(JobID(28))
        await queue.look()
        #expect(queue.notes[JobID(41)] == nil)
    }

    @Test("Whoever looks at another test stays with it when the next job begins")
    func staying() async throws {
        let service = try testQueue(images: folder)
        service.state.withLock { state in
            state.status.rendering = []
        }
        let queue = Queue(service)
        await queue.look()
        #expect(queue.current == JobID(42))
        queue.tests.choose(JobID(41))
        service.state.withLock { $0.status.rendering = [scriptTurn(.rendering)] }
        await queue.look()
        #expect(queue.current == JobID(42))
        queue.tests.choose(JobID(42))
        #expect(queue.current == JobID(21), "back at its own image, the app goes on with what renders")
    }

    @Test("The zoom stays with another test, and another job begins with all of its image")
    func zoom() async throws {
        let queue = Queue(try testQueue(images: folder))
        queue.pick(JobID(42))
        await queue.look()
        let tests = queue.tests
        tests.zoomer.set(1)
        #expect(tests.holds == JobID(42), "the next job doesn't take its place")
        tests.choose(JobID(41))
        tests.compare()
        tests.choose(JobID(39))
        #expect(tests.zoomer.zoom.level == 1)
        queue.pick(JobID(28))
        #expect(tests.zoomer.isFit)
    }

    @Test("A comparison starts with the test before, and the one on screen is never both sides")
    func comparing() async throws {
        let service = try testQueue(images: folder)
        let queue = Queue(service)
        queue.pick(JobID(42))
        await queue.look()
        let tests = queue.tests
        func sides() -> [Int?] { [tests.compared?.number, tests.shown?.number] }
        tests.compare()
        #expect(sides() == [41, 42] && tests.letter(JobID(41)) == "A" && tests.letter(JobID(42)) == "B")
        tests.choose(JobID(39))
        tests.choose(JobID(42))
        #expect(sides() == [39, 42], "the row changes A, and B stays what it is")
        tests.swap()
        #expect(sides() == [42, 39] && queue.current == JobID(42))
        for _ in 0..<3 { tests.step(by: 1) }
        #expect(sides() == [38, 39], "the keys step over B")
        #expect(tests.other(than: tests.current(for: try #require(queue.shown)))?.job == JobID(38))

        service.state.withLock { $0.older.removeAll { $0.job == JobID(38) } }
        // Something else has to change, too, because an older job is in no list.
        service.state.withLock { $0.status.ended[1].note = "Use this one." }
        await queue.look()
        #expect(sides() == [nil, 39], "A was removed from the history")
        tests.choose(JobID(31))
        tests.compare()
        #expect(sides() == [32, 31], "before the oldest one there is none")
        tests.isFull = true
        queue.pick(JobID(28))
        #expect(tests.compared == nil && !tests.isFull && tests.holds == nil)
        await queue.look()
        tests.compare()
        #expect(tests.compared == nil && !tests.canCompare, "it is the only one with its name")
    }

    @Test("The tests are asked for only when one of them has changed")
    func asking() async throws {
        let service = try testQueue(images: folder)
        let queue = Queue(service)
        func asked() -> Int { service.state.withLock { $0.asked.count { $0 == SeriesAsk.name } } }
        queue.pick(JobID(42))
        for _ in 0..<3 { await queue.look() }
        #expect(asked() == 1)
        service.state.withLock { $0.status.ended[1].note = "Use this one." }
        await queue.look()
        #expect(asked() == 2 && queue.tests.all[1].note == "Use this one.")
        // A sequence has its frames to look through.
        queue.pick(JobID(12))
        await queue.look()
        #expect(asked() == 2 && queue.tests.all.isEmpty)
    }

    /// It is never on the screen, but takes the keys as if it were in front.
    private final class FrontWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }
    private func press(_ key: Int, in window: NSWindow) {
        let code = [NSLeftArrowFunctionKey: 123, NSRightArrowFunctionKey: 124, 27: 53][key] ?? 0
        let text = String(UnicodeScalar(key)!)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(
                NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: key == 27 ? [] : [.function, .numericPad],
                    timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code))!)
        }
    }

    @Test("The arrow keys go from test to test")
    func keys() async throws {
        let queue = Queue(try testQueue(images: folder))
        queue.pick(JobID(42))
        await queue.look()
        let row = TestRow(name: "Still life", tests: queue.tests).modifier(Looks())
        try await show(row) { window, settle in
            window.makeFirstResponder(nil)
            window.selectNextKeyView(nil)
            try await settle()
            press(NSRightArrowFunctionKey, in: window)
            try await settle()
            #expect(queue.tests.chosen == JobID(41))
            press(NSRightArrowFunctionKey, in: window)
            press(NSLeftArrowFunctionKey, in: window)
            press(NSLeftArrowFunctionKey, in: window)
            try await settle()
            #expect(queue.tests.chosen == nil && queue.tests.marked == JobID(42))
        }
    }

    @Test("Escape goes back from the full window")
    func full() async throws {
        let queue = Queue(try testQueue(images: folder))
        queue.pick(JobID(42))
        await queue.look()
        queue.tests.isFull = true
        #expect(queue.tests.holds == JobID(42), "the next job doesn't take its place")
        try await show(MainWindow(queue: queue)) { window, settle in
            press(27, in: window)
            try await settle()
        }
        #expect(!queue.tests.isFull && queue.current == JobID(42))
    }

    @Test("What stands above an older test is about that one, and its button submits that one again")
    func olderTest() async throws {
        let service = try testQueue(images: folder)
        service.state.withLock { state in
            // Jobs that Bullpen runs can be submitted again, and scripts in a terminal of their own can't.
            for place in state.status.ended.indices { state.status.ended[place].log = "/bullpen.log" }
            for place in state.older.indices { state.older[place].log = "/bullpen.log" }
        }
        let queue = Queue(service)
        queue.pick(JobID(42))
        await queue.look()
        queue.tests.choose(JobID(41))
        await queue.look()
        let (new, old) = (
            try #require(queue.shown), queue.tests.current(for: try #require(queue.shown))
        )
        #expect(old.job == JobID(41) && JobScreen.state(of: new) != JobScreen.state(of: old))
        try await show(JobScreen(job: new, queue: queue).modifier(Looks())) { window, settle in
            _ = (NSApplication.shared as NSObject).perform(
                Selector(("accessibilitySetValue:forAttribute:")), with: true as NSNumber,
                with: "AXEnhancedUserInterface" as NSString)
            try await settle()
            func ask(_ one: NSObject, _ name: String) -> Any? {
                let question = Selector((name))
                return one.responds(to: question) ? one.perform(question)?.takeUnretainedValue() : nil
            }
            func all(_ one: NSObject, _ depth: Int = 0) -> [NSObject] {
                let children = ask(one, "accessibilityChildren") as? [NSObject] ?? []
                return [one] + (depth < 30 ? children.flatMap { all($0, depth + 1) } : [])
            }
            func words(_ one: NSObject) -> String {
                ["Label", "Title", "Value"].compactMap { ask(one, "accessibility\($0)") }
                    .map { ($0 as? NSAttributedString)?.string ?? "\($0)" }.joined(separator: " ")
            }
            let parts = all(try #require(window.contentView))
            #expect(parts.contains { words($0).contains(JobScreen.state(of: old)) })
            #expect(!parts.contains { words($0).contains(JobScreen.state(of: new)) })
            let button = try #require(parts.first { words($0).contains("Submit again") })
            _ = button.perform(Selector(("accessibilityPerformPress")))
            try await settle()
        }
        #expect(queue.screen == .new && queue.draft.origin?.job.job == JobID(41))
    }

    private func show(
        _ content: some View, _ work: (NSWindow, () async throws -> Void) async throws -> Void
    ) async throws {
        let view = NSHostingView(rootView: content)
        let window = FrontWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 1360, height: 880), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func settle() async throws {
            for _ in 0..<4 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await settle()
        try await work(window, settle)
    }

    @Test("A test says its number, its time and its note")
    func words() {
        var test = scriptTurn(.finished)
        test.note = "Too cold."
        let at = Date()
        #expect(TestThumbnail.words(test, at: at) == "Job 21, \(Reading.day(at)), Too cold.")
        #expect(TestRow.count(12) == "12 tests, newest first" && TestRow.count(200) == "The newest 200 tests")
    }
}
