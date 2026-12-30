import BullpenCore
import BullpenFrames
import BullpenPrograms
import BullpenProtocol
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import BullpenService

@Suite("Looking at finished frames")
final class LooksTests {
    private let root = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private let store: Store
    private let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
    private var frames: URL { root.appending(path: "frames") }

    init() throws {
        try FileManager.default.createDirectory(
            at: root.appending(path: "frames"), withIntermediateDirectories: true)
        store = try Store(folder: root.appending(path: "home"))
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func job(startedAt: Date? = nil) throws -> JobID {
        let request = JobRecord.Request(
            name: "shot", command: ["x"], directory: "/", environment: [:], sender: Sender(name: "You"),
            folder: frames.path, frames: FrameSet(1...30), frameCommand: ["x", "{frame}", "{into}"],
            workload: .gpu, waitsFor: [], allowPauses: true)
        let now = time.withLock { $0 }
        let job = try store.add(request, at: now).id
        try store.change(job) { $0.startedAt = startedAt ?? now }
        return job
    }
    private func finish(_ frame: Int, of job: JobID, gray: Double, seconds: Double = 10, scene: String = "a")
        throws
    {
        let context = CGContext(
            data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        if gray > 0 { context.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
        let url = frames.appending(path: "\(frame).png")
        let file = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(file, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(file))
        try store.record(
            FrameRecord(
                job: job, frame: frame, state: .done, files: ["\(frame).png"], seconds: seconds, attempts: 1,
                scene: scene, digest: try FrameDigest.of(["\(frame).png"], in: frames),
                at: time.withLock { $0 }))
    }
    private func looks() -> Looks { Looks(store: store) { [time] in time.withLock { $0 } } }
    /// Nothing starts here, also if a test takes its time.
    private func engine() throws -> Engine {
        let mac = PretendMac()
        mac.state.withLock { $0.hold = .queuePaused }
        return try Engine(store: store, mac: mac) { _ in throw NeverHappened(what: "a job started") }
    }

    @Test("Each frame is looked at once, and the checks say what stands out")
    func check() async throws {
        let (job, engine) = (try job(), try engine())
        for frame in 1...9 {
            try finish(
                frame, of: job, gray: frame == 4 ? 0 : frame == 7 ? 0.9 : 0.4, seconds: frame == 8 ? 60 : 10,
                scene: frame == 2 ? "older" : "a")
        }
        try store.change(job) { $0.findings.version = "a" }
        let before = try await engine.frames(of: job, since: nil)
        #expect(before.framesLeft == 9 && before.frames?.count == 9)
        #expect(before.frames?.compactMap(\.brightness).isEmpty == true)
        let looks = looks()
        while await looks.lookAtDue() {}
        let answer = try await engine.frames(of: job, since: before.version)
        #expect(answer.framesLeft == 0 && answer.version != before.version)
        let flags = Dictionary(
            uniqueKeysWithValues: (answer.frames ?? []).compactMap { one in
                one.flags.map { (one.frame, $0.map(\.kind)) }
            })
        #expect(flags == [2: [.olderScene], 4: [.oneColor], 7: [.jump], 8: [.slow]])
        #expect(answer.frames?[2].change == 0 && (answer.frames?[3].change ?? 0) > 0.2)
        #expect(answer.frames?[0].file == frames.appending(path: "1.png").path)
        // Nothing has changed, so nothing is sent again.
        let again = try await engine.frames(of: job, since: answer.version)
        #expect(again.frames == nil && again.version == answer.version)
        // Rendered again, it is looked at again.
        try finish(4, of: job, gray: 0.4)
        #expect(try await engine.frames(of: job, since: answer.version).framesLeft == 1)
        while await looks.lookAtDue() {}
        #expect(try await engine.frames(of: job, since: nil).frames?[3].flags == nil)
    }

    @Test("The first frame after the program was opened may take longer")
    func firstOnes() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func frame(_ number: Int, _ seconds: Double, endsAt end: Double) -> FrameRecord {
            FrameRecord(
                job: JobID(1), frame: number, state: .done, files: [], seconds: seconds, attempts: 1,
                at: start.addingTimeInterval(end))
        }
        let frames = [
            frame(1, 16, endsAt: 16), frame(2, 10, endsAt: 26.5), frame(3, 10, endsAt: 37),
            // Rendered again, much later and in the middle of the shot.
            frame(9, 17, endsAt: 5000), frame(4, 10, endsAt: 5011),
        ]
        #expect(Engine.firstOnes(frames, loading: 4) == [1, 9])
    }

    @Test("A frame that is gone holds up no other one")
    func missing() async throws {
        let (job, engine) = (try job(), try engine())
        for frame in 1...12 { try finish(frame, of: job, gray: 0.4) }
        try FileManager.default.removeItem(at: frames.appending(path: "2.png"))
        let looks = looks()
        while await looks.lookAtDue() {}
        let seen = try store.framesWithLooks(of: job)
        #expect(seen.allSatisfy(\.isSeen) && seen.filter { $0.look == nil }.map(\.frame.frame) == [2])
        #expect(try await engine.frames(of: job, since: nil).framesLeft == 0)
    }

    @Test(
        "After chosen frames came from a scene with another size, only what differs from the others has the wrong size"
    )
    func otherSize() async throws {
        let (job, engine) = (try job(), try engine())
        for frame in 1...5 { try finish(frame, of: job, gray: 0.4) }
        try store.change(job) {
            $0.findings.scene = SceneFacts(files: [])
            ($0.findings.scene!.width, $0.findings.scene!.height, $0.findings.scene!.isSizeOfEveryFile) = (
                128, 72, true
            )
        }
        let looks = looks()
        while await looks.lookAtDue() {}
        func wrong() async throws -> [Int] {
            (try await engine.frames(of: job, since: nil).frames ?? []).filter {
                $0.flags?.contains { $0.kind == .wrongSize } == true
            }.map(\.frame)
        }
        #expect(try await wrong() == [1, 2, 3, 4, 5])
        // Somebody has changed the scene, and nobody asked to render everything again.
        try await engine.set("rerender-flagged", to: "on")
        try store.change(job) {
            ($0.state, $0.endedAt, $0.findings.sendsBack) = (.finished, self.time.withLock { $0 }, true)
        }
        await engine.sendBackFlagged()
        #expect(try store.job(job)?.framesAgain == nil && store.job(job)?.state == .finished)
        for var frame in try store.frames(of: job) {
            frame.isAgain = true
            try store.record(frame)
        }
        #expect(try await wrong().isEmpty)
    }

    @Test("Flagged frames go back once, and only if the owner wants that")
    func sendBack() async throws {
        let (job, engine) = (try job(), try engine())
        for frame in 1...5 { try finish(frame, of: job, gray: frame == 3 ? 0 : 0.4) }
        try store.change(job) {
            ($0.state, $0.endedAt) = (.finished, self.time.withLock { $0 })
            $0.request.frames = FrameSet(1...5)
        }
        let looks = looks()
        while await looks.lookAtDue() {}
        await engine.sendBackFlagged()
        #expect(try store.job(job)?.findings.again == nil, "it is off at first")
        try await engine.set("rerender-flagged", to: "on")
        await engine.sendBackFlagged()
        #expect(try store.job(job)?.findings.again == nil, "it ended before somebody wanted that")
        try store.change(job) { $0.findings.sendsBack = true }
        try store.mark(FrameSet([3]), of: job)
        // Also if somebody has taken it off the lists meanwhile, and then it is back on them.
        #expect(try store.removeFromLists([job]) == 1 && store.history().isEmpty)
        await engine.sendBackFlagged()
        #expect(try store.job(job)?.framesAgain == FrameSet([3]))
        #expect(try store.job(job)?.findings.isRemoved == nil)
        #expect(try store.marked(of: job).isEmpty)
        let report = try await engine.report(try #require(store.job(job)), isDetailed: true) { _ in "" }
        #expect(report.framesDone == 4 && report.details?.framesAgain == FrameSet([3]))
        // It comes back the same. Whoever made it black may want that.
        try finish(3, of: job, gray: 0)
        try store.change(job) {
            ($0.state, $0.findings.again, $0.endedAt) = (.finished, nil, self.time.withLock { $0 })
        }
        while await looks.lookAtDue() {}
        await engine.sendBackFlagged()
        #expect(try store.job(job)?.findings.again == nil)
    }

    @Test(
        "The command for the end waits until the checks send nothing back, and then has the frames to itself")
    func commandAfterChecks() async throws {
        let (job, engine) = (try job(), try engine())
        let home = BullpenHome(environment: ["BULLPEN_HOME": root.appending(path: "home").path])
        let afterwards = Afterwards(
            store: store, workshop: try Workshop(home: home, store: store, environment: [:]), engine: engine)
        let mark = root.appending(path: "ran.txt")
        func runs() -> Int { (try? String(contentsOf: mark, encoding: .utf8).count) ?? 0 }
        func end() throws {
            try store.change(job) {
                ($0.state, $0.endedAt, $0.findings.sendsBack) = (.finished, self.time.withLock { $0 }, true)
                $0.findings.again = nil
            }
        }
        try await engine.set("rerender-flagged", to: "on")
        for frame in 1...5 { try finish(frame, of: job, gray: frame == 3 ? 0 : 0.4) }
        try store.change(job) {
            $0.request.frames = FrameSet(1...5)
            $0.request.afterwards = ["/bin/sh", "-c", "printf x >> '\(mark.path)'"]
        }
        try end()
        await afterwards.runDue()
        await afterwards.wait()
        #expect(runs() == 0, "nobody has looked at the frames yet")
        let looks = looks()
        while await looks.lookAtDue() {}
        await engine.sendBackFlagged()
        #expect(try store.job(job)?.state.hasEnded == false)
        await afterwards.runDue()
        await afterwards.wait()
        #expect(runs() == 0)
        try finish(3, of: job, gray: 0)
        try end()
        while await looks.lookAtDue() {}
        await engine.sendBackFlagged()
        await afterwards.runDue()
        await afterwards.wait()
        #expect(runs() == 1)
        // Something new to find doesn't take the frames away from the command.
        try finish(4, of: job, gray: 0)
        while await looks.lookAtDue() {}
        await engine.sendBackFlagged()
        #expect(try store.job(job)?.state == .finished)
        // Checks that can't go on don't hold it up forever.
        try store.change(job) { $0.state = .waiting }
        try end()
        try finish(5, of: job, gray: 0.4)
        await afterwards.runDue()
        await afterwards.wait()
        #expect(runs() == 1)
        #expect(await !engine.isOver(try #require(try store.job(job))))
        let ended = try #require(try store.job(job))
        var asked = 0
        while await !engine.isOver(ended), asked < 2000 { asked += 1 }
        #expect(1700...1800 ~= asked)
        // Copies are another matter, because the command may delete the frames.
        try store.change(job) { $0.request.copyTo = "/copies" }
        #expect(await !engine.isOver(ended))
    }

    @Test("Older jobs wait until somebody asks, and a folder that is away is tried again")
    func rests() async throws {
        let old = try job(startedAt: time.withLock { $0 }.addingTimeInterval(-30 * 86400))
        try finish(1, of: old, gray: 0.5)
        let looks = looks()
        #expect(await looks.lookAtDue() == false)
        #expect(try store.framesWithLooks(of: old)[0].isSeen == false)
        await looks.want(old)
        try FileManager.default.moveItem(at: frames, to: root.appending(path: "away"))
        await looks.lookAtDue()
        #expect(await looks.lookAtDue() == false, "it rests")
        try FileManager.default.moveItem(at: root.appending(path: "away"), to: frames)
        time.withLock { $0 += 301 }
        await looks.want(old)
        await looks.lookAtDue()
        #expect(try store.framesWithLooks(of: old)[0].look != nil)
    }

    @Test("Two weeks after a job has ended, only what somebody still looks at keeps its small pictures")
    func forgetting() async throws {
        func days(_ count: Double) { time.withLock { $0 += count * 86400 } }
        func seen(_ job: JobID) throws -> Bool { try store.framesWithLooks(of: job)[0].isSeen }
        let looks = looks()
        let (old, asked, running) = (try job(), try job(), try job())
        for job in [old, asked, running] { try finish(1, of: job, gray: 0.5) }
        while await looks.lookAtDue() {}
        for job in [old, asked] {
            try store.change(job) {
                ($0.state, $0.endedAt) = (.finished, time.withLock { $0 })
                $0.findings.sendsBack = true
            }
        }
        days(13)
        while await looks.lookAtDue() {}
        #expect(try seen(old) && seen(asked))
        days(1.5)
        await looks.want(asked)
        while await looks.lookAtDue() {}
        #expect(try !seen(old) && seen(asked) && seen(running))
        #expect(try store.job(old)?.findings.sendsBack == nil, "nothing goes back after that")
        #expect(try store.frames(of: old).count == 1 && store.frameTimes(of: old).first?.seconds == 10)
        // It stays away by itself, and comes back for whoever opens the job.
        days(1)
        while await looks.lookAtDue() {}
        #expect(try !seen(old) && !seen(asked))
        await looks.want(old)
        while await looks.lookAtDue() {}
        #expect(try store.framesWithLooks(of: old)[0].look != nil)
    }

    @Test("What a check or a command still has to do after a long time off comes before forgetting")
    func dueFirst() async throws {
        func end(_ job: JobID, then command: [String]? = nil) throws {
            try store.change(job) {
                ($0.state, $0.endedAt, $0.findings.sendsBack) = (.finished, time.withLock { $0 }, true)
                $0.request.afterwards = command
            }
        }
        let (unseen, waits, seen) = (try job(), try job(), try job())
        for job in [unseen, waits, seen] { for frame in 1...2 { try finish(frame, of: job, gray: 0.5) } }
        let before = looks()
        while await before.lookAtDue() {}
        // One more came in, and then the Mac was off for a while.
        try finish(3, of: unseen, gray: 0)
        for job in [unseen, seen] { try end(job) }
        try end(waits, then: ["./done.sh"])
        time.withLock { $0 += 15 * 86400 }
        let looks = looks()
        await looks.lookAtDue()
        for job in [unseen, waits, seen] {
            #expect(try store.framesWithLooks(of: job)[0].isSeen, "nothing goes right after a start")
        }
        time.withLock { $0 += 3700 }
        await looks.lookAtDue()
        for job in [unseen, waits] {
            #expect(try store.framesWithLooks(of: job)[0].isSeen)
            #expect(try store.job(job)?.findings.sendsBack == true)
        }
        #expect(try !store.framesWithLooks(of: seen)[0].isSeen)
    }

    @Test("A file that macOS can't open is tried once")
    func unknown() async throws {
        let job = try job()
        try Data("no picture".utf8).write(to: frames.appending(path: "1.abc"))
        try store.record(
            FrameRecord(
                job: job, frame: 1, state: .done, files: ["1.abc"], attempts: 1, digest: "x",
                at: time.withLock { $0 }))
        let looks = looks()
        while await looks.lookAtDue() {}
        let seen = try store.framesWithLooks(of: job)[0]
        #expect(seen.isSeen && seen.look == nil)
    }
}
