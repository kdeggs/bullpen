import AppKit
import BullpenCore
import BullpenPictures
import BullpenProtocol
import BullpenVideo
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Synchronization
import Testing

@testable import BullpenScreens

@Suite("Looking through frames") @MainActor
struct FramesTests {
    private func frame(_ number: Int, _ change: (inout FramesAsk.Frame) -> Void = { _ in }) -> FramesAsk.Frame
    {
        var frame = FramesAsk.Frame(
            frame: number, file: nil, seconds: 10, at: Date(timeIntervalSince1970: 0), brightness: 0.5)
        change(&frame)
        return frame
    }
    private func list(_ frames: [FramesAsk.Frame], version: String = "1") -> FrameList {
        var list = FrameList()
        list.take(.init(version: version, frames: frames, framesLeft: 0), of: JobID(1))
        return list
    }

    @Test("Filters and orders show what they say, and the newest frame comes first")
    func filters() {
        var list = list([
            frame(1) { $0.isMarked = true }, frame(2) { ($0.flags, $0.seconds) = ([.init(.slow)], 60) },
            frame(3) { $0.isAgain = true }, frame(4) { ($0.flags, $0.change) = ([.init(.jump)], 0.5) },
            frame(5),
        ])
        #expect(list.picked == 5)
        for (filter, frames) in [
            (FrameList.Filter.marked, [1]), (.slow, [2]), (.rerendered, [3]), (.flagged, [4]),
            (.all, [1, 2, 3, 4, 5]),
        ] {
            list.filter = filter
            #expect(list.shown.map(\.frame) == frames && list.count(filter) == frames.count)
        }
        list.order = .slowest
        #expect(list.shown.map(\.frame) == [2, 1, 3, 4, 5])
        list.order = .change
        #expect(list.shown.first?.frame == 4)
        #expect(list.marked == FrameSet([1]))
    }

    @Test(
        "Whoever looks at a frame stays with it, whatever comes in, and the arrows go through what is shown")
    func picking() {
        var list = list([frame(1), frame(2), frame(3)])
        list.pick(2)
        list.take(
            .init(version: "2", frames: [frame(1), frame(2), frame(3), frame(4)], framesLeft: 1), of: JobID(1)
        )
        #expect(list.picked == 2 && list.left == 1)
        list.take(.init(version: "2", frames: nil, framesLeft: 0), of: JobID(1))
        #expect(list.all.count == 4 && list.picked == 2)
        list.move(by: 1)
        list.move(by: 1)
        list.move(by: 1)
        #expect(list.picked == 4)
        list.mark(1, true)
        list.filter = .marked
        #expect(list.picked == 1, "whoever filters wants to see one of those")
        list.pick(99)
        #expect(list.picked == 1)
        // Taking a mark away goes on from there.
        for frame in [1, 3, 4] { list.mark(frame, true) }
        list.pick(3)
        list.mark(3, false)
        #expect(list.shown.map(\.frame) == [1, 4] && list.picked == 3)
        list.move(by: 1)
        #expect(list.picked == 4)
        // Another job begins with its own.
        list.take(.init(version: "9", frames: [frame(7)], framesLeft: 0), of: JobID(2))
        #expect(list.picked == 7 && list.filter == .all)
        list.take(.init(version: "10", frames: [], framesLeft: 0), of: JobID(2))
        #expect(list.picked == nil && list.current == nil)
        list.move(by: 1)
    }

    @Test("With the slowest first, another job begins with its slowest")
    func slowest() {
        var list = list([frame(1)])
        list.order = .slowest
        list.take(
            .init(version: "9", frames: [frame(7), frame(8) { $0.seconds = 90 }, frame(9)], framesLeft: 0),
            of: JobID(2))
        #expect(list.picked == 8)
        list.move(by: 1)
        #expect(list.picked == 7)
    }

    @Test(
        "Few pictures are read at a time, the last one asked for first, and none waits for a drive that hangs"
    )
    func slots() async throws {
        // Nobody gives up here, however busy the Mac is.
        let slots = Pictures.Slots(patience: .seconds(3600))
        let state = Mutex((now: 0, most: 0, order: [Int]()))
        let gate = DispatchSemaphore(value: 0)
        await withTaskGroup(of: Void.self) { group in
            for number in 0..<20 {
                group.addTask {
                    await slots.use {
                        state.withLock { ($0.now, $0.most) = ($0.now + 1, max($0.most, $0.now + 1)) }
                        if number < 6 { gate.wait() }
                        state.withLock {
                            $0.now -= 1
                            $0.order.append(number)
                        }
                    }
                }
                // Each stands in line, or has begun, before the next one comes.
                while state.withLock({ $0.now }) + (await slots.waitingCount) <= number {
                    try? await Task.sleep(for: .milliseconds(1))
                }
            }
            for _ in 0..<6 { gate.signal() }
        }
        let (most, order) = state.withLock { ($0.most, $0.order) }
        #expect(most == 6 && order.count == 20)
        #expect(order.firstIndex(of: 19)! < order.firstIndex(of: 6)!)
        // One that hangs gives its place away after a while.
        let impatient = Pictures.Slots(places: 1, patience: .milliseconds(50))
        let hanging = Task { await impatient.use { gate.wait() } }
        let first = Task { await impatient.use(for: "a") { state.withLock { $0.order.append(100) } } }
        while await impatient.waitingCount < 1 { try await Task.sleep(for: .milliseconds(1)) }
        let second = Task { await impatient.use(for: "b") { state.withLock { $0.order.append(200) } } }
        while await impatient.waitingCount < 2 { try await Task.sleep(for: .milliseconds(1)) }
        // Somebody comes back to the first one.
        await impatient.moveUp("a")
        await first.value
        await second.value
        #expect(state.withLock { $0.order.suffix(2) } == [100, 200])
        gate.signal()
        await hanging.value
        let task = Task { await Pictures.shared.picture(.init(path: "/none", at: Date(), side: 9)) }
        task.cancel()
        #expect(await task.value == nil)
    }

    @Test("Large pictures never push out the small ones, and the ones used last stay")
    func cache() throws {
        func picture(_ side: Int) throws -> Pictures.Picture {
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            return .init(image: try #require(context.makeImage()), width: side, height: side)
        }
        func key(_ number: Int) -> Pictures.Key {
            .init(path: "\(number)", at: Date(timeIntervalSince1970: 0), side: 9)
        }
        var cache = Pictures.Cache(limit: 3 * 40_000)
        for number in 1...3 { cache.keep(try picture(100), for: key(number)) }
        #expect(cache.use(key(1)) != nil)
        cache.keep(try picture(100), for: key(4))
        #expect(cache.use(key(2)) == nil && cache.use(key(1)) != nil && cache.use(key(3)) != nil)
        cache.keep(try picture(400), for: key(5))
        #expect(cache.use(key(5)) != nil && cache.use(key(1)) == nil, "one always stays")
    }

    @Test("The picture is the one of the frame that is named, also if an earlier one arrives late")
    func latePicture() async throws {
        let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The first one takes long to read.
        for (name, gray, side) in [("slow", 1.0, 9000), ("fast", 0.0, 64)] {
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let file = CGImageDestinationCreateWithURL(
                folder.appending(path: name) as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(file, context.makeImage()!, nil)
            #expect(CGImageDestinationFinalize(file))
        }
        let job = JobReport(
            job: JobID(1), name: "Shot", state: .finished, submittedBy: "You", addedAt: Date(), command: ["x"]
        )
        func view(_ name: String, _ number: Int) -> FrameView {
            FrameView(
                job: job,
                chosen: .init(
                    frame: number, file: folder.appending(path: name).path, seconds: nil,
                    at: Date(timeIntervalSince1970: 0)),
                overlay: .off, hasGrid: false)
        }
        let host = NSHostingView(rootView: view("slow", 95))
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 200, height: 200), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        host.rootView = view("fast", 94)
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let middle = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2))
        #expect(middle.redComponent < 0.1, "the white one came late")
    }

    @Test("The histogram counts the pixels of the picture, and letterboxes don't press it flat")
    func histogram() throws {
        let context = CGContext(
            data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Black bars, then two halves of one color each, one twice as large as the other.
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        context.setFillColor(red: 0.5, green: 0.25, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 20, width: 100, height: 40))
        context.setFillColor(red: 0.5, green: 0.9, blue: 0.25, alpha: 1)
        context.fill(CGRect(x: 0, y: 60, width: 100, height: 20))
        let image = try #require(context.makeImage())
        let histogram = try #require(Histogram(image))
        func peaks(_ values: [Double]) -> [Int] { values.indices.filter { values[$0] > 0 } }
        #expect(peaks(histogram.red) == [0, 32] && histogram.red[32] == 1)
        #expect(peaks(histogram.green) == [0, 16, 57] && abs(histogram.green[16] - 2.0 / 3) < 0.01)
        #expect(peaks(histogram.blue) == [0, 16, 47] && abs(histogram.blue[16] - 1.0 / 3) < 0.01)
        // The bars count, too, although they would press the curves flat.
        #expect(histogram.words == "60% dark, 20% medium, 20% bright", "\(histogram.words)")
    }

    @Test("A comparison goes along from frame to frame, and says so where there is nothing to compare")
    func comparison() {
        func version(_ day: Double, _ job: Int?) -> VersionsAsk.Version {
            .init(
                file: "/\(day)", at: Date(timeIntervalSince1970: day * 86400), job: job.map { JobID($0) },
                name: job.map { "Shot \($0)" })
        }
        let versions = [version(5, 3), version(4, nil), version(3, nil), version(2, 1)]
        let choices = Comparison.choices(versions)
        #expect(choices.map(\.comparison) == [.replaced, .job(JobID(3), "Shot 3"), .job(JobID(1), "Shot 1")])
        #expect(Comparison.replaced.version(in: versions)?.file == "/4.0")
        #expect(Comparison.job(JobID(1), "").version(in: versions)?.file == "/2.0")
        #expect(
            Comparison.job(JobID(9), "").version(in: versions) == nil
                && Comparison.replaced.version(in: []) == nil)
        #expect(FramesScreen.title(versions[0]).hasPrefix("Shot 3, job 3"))
        #expect(FramesScreen.title(versions[1]).hasPrefix("Replaced"))
        let gone = Comparison.file("/none/still.png").version(in: [])
        #expect(gone.map(FramesScreen.title) == "still.png", "nobody knows when it was saved")
    }

    @Test("The arrows go through the contact sheet row by row")
    func sheet() {
        #expect(
            ContactSheet.columns(in: 1232, size: 96) == 11 && ContactSheet.columns(in: 50, size: 320) == 1)
        var list = list((1...30).map { frame($0) })
        list.pick(15)
        list.move(by: 11)
        #expect(list.picked == 26)
        list.move(by: 11)
        #expect(list.picked == 30)
        list.move(by: -11)
        #expect(list.picked == 19)
    }

    @Test(
        "Timecodes count from the first frame of the sequence, whatever its number",
        arguments: [
            (0, 0, 25.0, "00:00:00:00"), (1, 1, 24, "00:00:00:00"), (1001, 1001, 24, "00:00:00:00"),
            (810, 1, 24, "00:00:33:17"), (90_062, 1, 25, "01:00:02:11"),
        ])
    func timecode(_ frame: Int, _ start: Int, _ fps: Double, _ text: String) {
        #expect(FrameList.timecode(frame, from: start, fps: fps) == text)
        #expect(FrameList.timecode(frame, from: start, fps: nil) == nil)
        #expect(FrameList.timecode(start - 1, from: start, fps: fps) == nil)
    }

    @Test("A frame has the timecode of its place in the video, also with frames missing before it")
    func timecodeInVideo() {
        // Every tenth frame, and the first one isn't there yet.
        let files = [11: "11.png", 21: "21.png"]
        let places = VideoExport.places(1...21, in: files).files
        let found = list(files.keys.sorted().map { frame($0) })
        var job = pretendJob(1, "Shot", .rendering) { _ in }
        job.details = .init()
        job.details?.frames = FrameSet([1, 11, 21])
        #expect(places.lastIndex(of: "21.png") == 20)
        #expect(FrameList.timecode(21, from: found.start(of: job), fps: 24) == "00:00:00:20")
        // Without a range, the frames that are there say where it begins.
        job.details = nil
        #expect(found.start(of: job) == 11)
    }

    @Test("A frame that is loading, one that can't be opened and a black one don't sound the same")
    func withoutPicture() throws {
        #expect(SmallPicture.instead(nil, isGone: false) == "loading")
        #expect(SmallPicture.instead(nil, isGone: true) == "can't be opened")
        #expect(StripFrame.words(frame(7), instead: "can't be opened").hasPrefix("Frame 7, can't be opened"))
        let black = frame(7) { $0.flags = [.init(.oneColor)] }
        #expect(StripFrame.words(black).hasSuffix("One solid color"))
    }

    @Test("A mark doesn't hide what a check has found")
    func label() {
        #expect(SheetFrame.labels(frame(1)).isEmpty)
        let marked = SheetFrame.Label(text: "Marked", isMark: true)
        #expect(SheetFrame.labels(frame(1) { $0.isMarked = true }) == [marked])
        #expect(
            SheetFrame.labels(frame(1) { ($0.isMarked, $0.flags) = (true, [.init(.jump)]) })
                == [marked, .init(text: "Jump", isMark: false)], "each in a color of its own")
    }

    @Test("A filter goes to its first frame, and several can be chosen to mark them together")
    func several() {
        var list = FrameList()
        let frames = (1...9).map { number in
            frame(number) { if number == 4 || number == 7 { $0.flags = [.init(.slow, "1:41")] } }
        }
        list.take(.init(version: "1", frames: frames, framesLeft: 0), of: JobID(1))
        #expect(list.picked == 9)
        list.filter = .slow
        #expect(list.picked == 4 && list.shown.map(\.frame) == [4, 7])
        list.filter = .all
        #expect(list.picked == 4, "that one is still there")
        list.toggle(6)
        list.toggle(8)
        #expect(list.selected == FrameSet([4, 6, 8]))
        list.toggle(6)
        list.toggle(8)
        #expect(list.selected.isEmpty && list.picked == 4, "one alone is the one on screen")
        list.extend(to: 2)
        #expect(list.selected == FrameSet(2...4))
        list.move(by: 1)
        #expect(list.selected.isEmpty && list.picked == 5)
        // With the keys, from the frame on screen and back again.
        for _ in 1...3 { list.extend(by: 1) }
        #expect(list.selected == FrameSet(5...8) && list.end == 8 && list.picked == 5)
        list.extend(by: -1)
        #expect(list.selected == FrameSet(5...7))
        // Taking out the one on screen puts another one there.
        list.toggle(5)
        #expect(list.selected == FrameSet(6...7) && list.picked == 6)
        // A command is never for frames that nobody sees.
        list.filter = .slow
        #expect(list.selected.isEmpty && list.shown.map(\.frame) == [4, 7])
        list.filter = .all
        list.pick(4)
        for frame in 6...8 { list.toggle(frame) }
        list.filter = .slow
        #expect(list.picked == 4 && list.selected == FrameSet([4, 7]))
    }

    @Test("The strip and the contact sheet never show the pictures of another job", arguments: [false, true])
    func picturesOfTheirOwn(isSheet: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = try #require(
            CGContext(
                data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 640,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
        let file = folder.appending(path: "pink.png")
        let target = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(target, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(target))
        func frames(_ path: String) -> [FramesAsk.Frame] {
            (1...4).map { number in frame(number) { $0.file = path } }
        }
        let service = try busyQueue()
        let queue = Queue(service)
        queue.screen = .frames
        for (job, path) in [(11, "/no such file.png"), (12, file.path)] {
            service.state.withLock { $0.frames = frames(path) }
            queue.pick(JobID(job))
            await queue.look()
        }
        #expect(queue.frames.job == JobID(12))
        struct Shown: View {
            let queue: Queue
            let isSheet: Bool
            var body: some View {
                if isSheet {
                    ContactSheet(queue: queue, rendered: nil) {}
                } else {
                    FramesScreen(queue: queue).strip
                }
            }
        }
        let content = Shown(queue: queue, isSheet: isSheet).environment(\.colorScheme, .dark)
        let view = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 700, height: 400), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.contentView = view
        func pink() async throws -> Int {
            for _ in 0..<8 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
            }
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            var count = 0
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 6) {
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 6) {
                    guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                    if color.redComponent > 0.8, color.blueComponent > 0.8, color.greenComponent < 0.4 {
                        count += 1
                    }
                }
            }
            return count
        }
        #expect(try await pink() > 50)
        queue.pick(JobID(11))
        #expect(queue.frames.job == JobID(11) && queue.frames.all.count == 4, "there at once")
        #expect(try await pink() == 0)
    }

    @Test("The lamps move only while something renders, and never for whoever asks for less motion")
    func lamps() async throws {
        let field = Floodlights.Field(frame: CGRect(x: 0, y: 0, width: 800, height: 50))
        func show(_ isLit: Bool, still: Bool = false) {
            field.show(isLit: isLit, isDark: true, keepsStill: still)
            field.layout()
        }
        show(false)
        #expect(field.moving == 0)
        show(true)
        #expect(field.moving == 2)
        show(true, still: true)
        #expect(field.moving == 0)
        show(true)
        #expect(field.moving == 2)
        // Off again while they are still going on: they move until it is dark.
        show(false)
        #expect(field.moving == 2)
        for _ in 0..<100 where field.moving > 0 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(field.moving == 0)
    }

    @Test("The button says which frames its command is for")
    func command() {
        #expect(FrameFacts.copies(91, FrameSet()) == "Copy re-render command")
        #expect(FrameFacts.copies(91, FrameSet([5])) == "Copy command for marked frame 5")
        #expect(FrameFacts.copies(91, FrameSet([5, 6])) == "Copy command for 2 marked frames")
    }

    @Test("A check that nobody has made yet doesn't pass")
    func checks() {
        var job = JobReport(
            job: JobID(1), name: "Shot", state: .finished, submittedBy: "You", addedAt: Date(), command: ["x"]
        )
        let plain = FrameFacts.checks(frame(1), job, isSeen: true).map(\.name)
        #expect(!plain.contains("Scene version"), "a plain command has no scene")
        var details = JobReport.Details()
        details.scene = .init()
        details.scene?.isVersionKnown = true
        job.details = details
        func results(_ frame: FramesAsk.Frame, isSeen: Bool = true) -> [String: Bool?] {
            Dictionary(
                uniqueKeysWithValues: FrameFacts.checks(frame, job, isSeen: isSeen).map {
                    ($0.name, $0.isGood)
                })
        }
        #expect(results(frame(1)).values.allSatisfy { $0 == true })
        let unseen = results(frame(1), isSeen: false)
        #expect(
            unseen["Transparent or solid color"] == .some(nil)
                && unseen["Scene version"] == true)
        let bad = results(
            frame(1) { ($0.flags, $0.isChecked) = ([.init(.oneColor), .init(.slow, "1:41")], false) })
        #expect(
            bad["Transparent or solid color"] == false && bad["Render time vs. adjacent frames"] == false)
        #expect(bad["Read back in full"] == .some(nil))
        // The first frame has none before it, and a short job has too few to compare.
        let alone = results(frame(1) { $0.notChecked = [.jump, .slow, .wrongSize, .olderScene] })
        #expect(alone.filter { $0.value == .some(nil) }.count == 4)
        #expect(FrameFacts.command(JobID(12), 95, FrameSet()) == "bullpen rerender 12 95")
        #expect(FrameFacts.command(JobID(12), 95, FrameSet([3, 4, 9])) == "bullpen rerender 12 3-4,9")
    }

    @Test("Marking and re-rendering reach the service, and a mark shows at once")
    func service() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        queue.screen = .frames
        await queue.look()
        #expect(queue.frames.job == JobID(12) && queue.frames.all.count == 96)
        await queue.mark(95, true)
        #expect(queue.frames.marked.contains(95))
        await queue.rerender(queue.frames.marked)
        #expect(service.state.withLock { $0.changes }.suffix(2) == ["mark 95", "rerender 71,91,95"])
    }

    @Test("A mark that doesn't reach the service goes away again")
    func failedMark() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        queue.screen = .frames
        await queue.look()
        let before = queue.frames.marked
        service.state.withLock { $0.refusal = Problem(.notPossibleNow, "Not now") }
        await queue.mark(95, !before.contains(95))
        #expect(queue.frames.marked == before && queue.problem != nil)
    }

    @Test("The screen stays with one job, and frames never stand under the name of another")
    func oneJob() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        queue.screen = .frames
        await queue.look()
        let first = try #require(queue.frames.job)
        // The render ends, and something else runs.
        service.state.withLock { state in
            let job = state.status.rendering.removeFirst()
            state.status.ended.insert(job, at: 0)
        }
        await queue.look()
        #expect(queue.current == first && queue.frames.job == first)
        let other = try #require(queue.ended.last?.job)
        queue.pick(other)
        #expect(queue.frames.job == nil && queue.frames.all.isEmpty)
        queue.pick(first)
        await queue.look()
        queue.screen = .live
        #expect(queue.picked == first, "picked by hand, it stays")
        let fresh = Queue(service)
        fresh.screen = .frames
        await fresh.look()
        #expect(fresh.picked != nil)
        fresh.screen = .live
        #expect(fresh.picked == nil, "elsewhere the app goes on with whatever renders")
    }

    @Test("The line shows which frames are there, in whatever order they come")
    func track() {
        let line = FramesScreen.Line(FrameSet(1...21))
        let parts = line.parts(FrameSet([1, 11, 12, 21]))
        #expect(parts.count == 3 && parts[0].lowerBound == 0 && parts[2].upperBound == 1)
        #expect(abs(parts[1].lowerBound - 0.475) < 1e-9 && abs(parts[1].upperBound - 0.575) < 1e-9)
        #expect(FramesScreen.Line(FrameSet([5])).parts(FrameSet([5])).count == 1)
        #expect(line.frame(at: 0.5) == 11 && line.frame(at: 2) == 21 && line.frame(at: -1) == 1)
        // Every tenth frame of a shot is all of its job, so nothing is missing in between.
        let tenth = FramesScreen.Line(FrameSet((0..<24).map { $0 * 10 + 1 }))
        let whole = tenth.parts(tenth.all)
        #expect(
            whole.count == 24
                && zip(whole.dropFirst(), whole).allSatisfy { abs($0.lowerBound - $1.upperBound) < 1e-9 })
        #expect(tenth.place(231) == 1 && tenth.frame(at: tenth.place(101)) == 101)
        #expect(FramesScreen.Line(FrameSet()).frame(at: 0.5) == nil)
    }

    @Test("M marks the frame that is on screen, however somebody got there")
    func shortcut() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        queue.screen = .frames
        await queue.look()
        let view = NSHostingView(rootView: FramesScreen(queue: queue))
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 1200, height: 800), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.contentView = view
        func pressM() async throws {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            let key = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "m",
                    charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 46))
            #expect(window.performKeyEquivalent(with: key))
            try await Task.sleep(for: .milliseconds(200))
        }
        // On screen first with another frame, whose button says the same.
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        #expect(queue.frames.picked == 96 && queue.frames.current?.isMarked == nil)
        for _ in 0..<4 { queue.frames.move(by: -1) }
        #expect(queue.frames.picked == 92)
        try await pressM()
        #expect(service.state.withLock { $0.changes.last } == "mark 92")
    }

    /// What of an image is visible at 100% in a place of this size.
    private func part(of image: CGImage, around spot: UnitPoint, _ width: Double, _ height: Double) -> CGRect
    {
        let whole = Zoom(level: 1, spot: spot).rect(in: room(image, width, height))
        return CGRect(
            x: max(0, -whole.minX), y: max(0, -whole.minY), width: min(width, whole.width),
            height: min(height, whole.height))
    }
    private func room(_ image: CGImage, _ width: Double, _ height: Double) -> Zoom.Room {
        .init(
            image: CGSize(width: image.width, height: image.height),
            place: CGRect(x: 0, y: 0, width: width, height: height))
    }

    @Test("What is drawn at 100% has the pixels of the file, on every screen", arguments: [1.0, 2.0])
    func drawnPixels(_ scale: Double) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func bytes(_ image: CGImage) -> [UInt8] {
            var all = [UInt8](repeating: 0, count: image.width * image.height * 4)
            all.withUnsafeMutableBytes {
                CGContext(
                    data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return all
        }
        let context = CGContext(
            data: nil, width: 211, height: 119, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for place in 0..<(211 * 119) {
            context.setFillColor(gray: place % 3 == 0 ? 1 : Double(place * 7 % 97) / 97, alpha: 1)
            context.fill(CGRect(x: place % 211, y: place / 211, width: 1, height: 1))
        }
        let image = try #require(context.makeImage())
        for spot in [UnitPoint.center, .topLeading, UnitPoint(x: 0.7, y: 0.9)] {
            let renderer = ImageRenderer(
                content: PlacedImage(
                    image: image, rect: Zoom(level: 1, spot: spot).rect(in: room(image, 60, 40)), scale: scale
                )
                .frame(width: 60 / scale, height: 40 / scale))
            renderer.scale = scale
            let drawn = try #require(renderer.cgImage)
            #expect(drawn.width == 60 && drawn.height == 40)
            let part = part(of: image, around: spot, 60, 40)
            #expect(bytes(drawn) == bytes(try #require(image.cropping(to: part))))
        }
    }

    @Test(
        "At 100%, every pixel is the one in the file",
        arguments: [
            ("public.png", 8, false), ("public.png", 16, false), ("public.jpeg", 8, false),
            ("public.tiff", 16, false),
            ("com.ilm.openexr-image", 16, true),
        ])
    func pixels(_ type: String, _ bits: Int, _ isFloat: Bool) throws {
        var info = CGImageAlphaInfo.premultipliedLast.rawValue
        if isFloat { info |= CGBitmapInfo.floatComponents.rawValue }
        if bits == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        let space = CGColorSpace(name: isFloat ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: 211, height: 119, bitsPerComponent: bits, bytesPerRow: 0, space: space,
            bitmapInfo: info)!
        for place in 0..<(211 * 119) {
            context.setFillColor(
                red: Double(place * 7 % 97) / 97, green: Double(place * 13 % 89) / 89,
                blue: Double(place % 83) / 83,
                alpha: 1)
            context.fill(CGRect(x: place % 211, y: place / 211, width: 1, height: 1))
        }
        let file = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let made = CGImageDestinationCreateWithURL(file as CFURL, type as CFString, 1, nil)!
        CGImageDestinationAddImage(made, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(made))

        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let truth = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let opened = try #require(PictureFile.open(file.path))
        #expect(opened.width == 211 && opened.height == 119)
        for spot in [UnitPoint.center, .topLeading, .bottomTrailing, UnitPoint(x: 0.2, y: 0.9)] {
            let part = part(of: opened, around: spot, 60, 40)
            #expect(
                part.width == 60 && part.height == 40
                    && CGRect(x: 0, y: 0, width: 211, height: 119).contains(part))
            #expect(part.origin.x == part.origin.x.rounded() && part.origin.y == part.origin.y.rounded())
            let cut = try #require(opened.cropping(to: part))
            // A copy of its own, because a cut picture shares the bytes of the whole one.
            for (x, y) in [(0, 0), (59, 39), (17, 23)] {
                let own = try #require(cut.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
                let same = try #require(
                    truth.cropping(
                        to: CGRect(x: Int(part.minX) + x, y: Int(part.minY) + y, width: 1, height: 1)))
                #expect(drawn(own) == drawn(same))
            }
        }
        #expect(
            part(of: opened, around: .center, 900, 900)
                == CGRect(x: 0, y: 0, width: 211, height: 119))
    }

    /// One pixel with all its depth.
    private func drawn(_ image: CGImage) -> [Float] {
        var values = [Float](repeating: 0, count: 4)
        let info =
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        values.withUnsafeMutableBytes {
            CGContext(
                data: $0.baseAddress, width: 1, height: 1, bitsPerComponent: 32, bytesPerRow: 16,
                space: image.colorSpace!, bitmapInfo: info)!.draw(
                    image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return values
    }
}
