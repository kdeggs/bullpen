import AVFoundation
import AppKit
import BullpenCore
import BullpenProtocol
import BullpenVideo
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import BullpenScreens

@Suite("Export and playback") @MainActor
final class VideoTests {
    private let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    init() throws {
        try FileManager.default.createDirectory(
            at: folder.appending(path: "shot"), withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func save(_ frames: [Int]) throws -> [FramesAsk.Frame] {
        try frames.map { frame in
            let context = CGContext(
                data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(gray: Double(frame % 10) / 10, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            let file = folder.appending(path: "shot/f_\(frame).png")
            let made = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(made, context.makeImage()!, nil)
            #expect(CGImageDestinationFinalize(made))
            return FramesAsk.Frame(frame: frame, file: file.path, seconds: 1, at: Date())
        }
    }
    private func job() -> JobReport {
        var job = JobReport(
            job: JobID(1), name: "Shot", state: .finished, submittedBy: "You", addedAt: Date(),
            command: ["x"],
            folder: folder.appending(path: "shot").path)
        job.details = .init()
        job.details?.frames = FrameSet(1...12)
        return job
    }

    @Test("Quitting asks first if a video would be lost, and only then")
    func quit() async throws {
        _ = try save(Array(1...12))
        let queue = Queue(PretendService())
        var hasEnded = false
        func answer(_ isSure: Bool) -> NSApplication.TerminateReply {
            Quitting.answer(for: queue, asking: { isSure }, done: { hasEnded = true })
        }
        #expect(answer(false) == .terminateNow, "nothing would be lost, so nobody is asked")
        let export = queue.export(of: job())
        await export.lookAtFrames()
        export.start()
        #expect(queue.isExporting)
        #expect(answer(false) == .terminateCancel && export.isRunning)
        #expect(answer(true) == .terminateLater)
        while !hasEnded { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!export.isRunning && answer(false) == .terminateNow)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(left == ["shot"], "no half video, and nothing hidden")
    }

    @Test("What is filled in becomes the videos that it says, and a mistake stands there in words")
    func export() async throws {
        _ = try save(Array(1...12).filter { $0 != 7 })
        let export = VideoExporting(job())
        #expect(throws: VideoExporting.Incomplete.self) { _ = try export.plan() }
        await export.lookAtFrames()
        #expect(export.frameSize?.width == 320 && export.frames == "1-12" && export.name == "shot")
        #expect(try export.plan().missing == [7])
        #expect(ExportScreen.held(try export.plan()) == "The video repeats frame 6 for 7.")
        export.frames = "20-30"
        #expect(ExportScreen.held(try export.plan()) == "None of the frames in this range are in the folder.")
        export.frames = "1-12"
        #expect(!export.knowsRate, "nobody has said what it is, so the screen asks to check it")
        #expect(export.typed()?.contains("--missing") == false)
        export.start()
        await export.wait()
        #expect(export.problem?.contains("Frame 7 is missing") == true && !export.isRunning)
        export.repeatsMissing = true
        #expect(export.typed()?.contains("--missing repeat") == true)
        #expect(export.lines[0].size == .original, "1080p would be larger than the frames")
        export.lines[2].isOn = true
        export.start()
        #expect(export.isRunning)
        await export.wait()
        #expect(export.problem == nil && export.made.map(\.frames) == [12, 12] && export.repeated == [7])
        #expect(!export.isRunning)
        for name in ["shot-h264.mp4", "shot-prores.mov"] {
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: name).path))
        }
        export.start()
        await export.wait()
        #expect(export.problem?.contains("already exists") == true)
        for wrong in ["", "x", "0"] {
            export.fps = wrong
            #expect(throws: (any Error).self) { _ = try export.plan() }
        }
        #expect(
            ExportScreen.sizes((3840, 2160)) == [.original, .hd, .small]
                && ExportScreen.sizes((640, 360)) == [.original])
    }

    @Test("The shot of the job is exported, and not another one in the same folder")
    func shots() async throws {
        let frames = try save(Array(1...6))
        for frame in 1...8 {
            try FileManager.default.copyItem(
                at: folder.appending(path: "shot/f_1.png"),
                to: folder.appending(path: "shot/other_\(frame).png"))
        }
        var job = job()
        job.details?.frames = nil
        job.latestFrame = .init(frame: 6, file: frames.last?.file, seconds: 1, at: Date())
        let export = VideoExporting(job)
        await export.lookAtFrames()
        #expect(export.chosen?.name == "f_####.png" && export.frames == "1-6")
        #expect(
            export.typed()?.contains("--sequence f_####.png") == true
                || export.typed()?.contains("--sequence 'f_####.png'") == true)
        export.choose("other_####.png")
        await export.lookAtFrames()
        #expect(try export.frames == "1-8" && export.plan().sequence.name == "other_####.png")
        // Without a known frame, nobody guesses.
        job.latestFrame = nil
        let open = VideoExporting(job)
        await open.lookAtFrames()
        #expect(open.chosen == nil)
        #expect(throws: VideoExporting.Incomplete.self) { _ = try open.plan() }
        export.fps = "23,976"
        #expect(export.typed()?.contains("--fps 23.976") == true)
    }

    @Test(
        "Frames that came after somebody opened the form are in the video, and every job has a form of its own"
    )
    func laterFrames() async throws {
        _ = try save(Array(1...6))
        let queue = Queue(PretendService())
        let export = queue.export(of: job())
        await export.lookAtFrames()
        #expect(try export.plan().missing == Array(7...12))
        _ = try save(Array(7...12))
        export.start()
        await export.wait()
        #expect(export.made.map(\.frames) == [12] && export.repeated.isEmpty)
        var second = job()
        second.job = JobID(2)
        #expect(queue.export(of: second) !== export && queue.export(of: job()) === export)
        // The scene has another exposure now, and somebody empties the field for the frames.
        var changed = job()
        changed.look = "/looks/new.png"
        #expect(queue.export(of: changed).look == "/looks/new.png")
        #expect(try export.plan().look == "/looks/new.png")
        export.frames = ""
        await export.lookAtFrames()
        #expect(export.frames.isEmpty)
        #expect(try export.plan().wanted == Array(1...12), "an empty field means all of them")
        #expect(export.typed()?.contains("--frames") == false && export.typed()?.contains("--fps 24") == true)
        export.frames = "3-5"
        export.choose("f_####.png")
        #expect(export.frames == "3-5", "it is the shot that stands there already")
    }

    @Test("One damaged frame doesn't keep the others from playing")
    func damaged() async throws {
        let frames = try save(Array(1...4))
        try Data().write(to: URL(filePath: frames[0].file!))
        let playback = Playback()
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: 2)
        await playback.wait()
        #expect(playback.isReady && playback.problem == nil && playback.count == 4)
        playback.close()
    }

    @Test("The free space is that of the drive that the videos go to")
    func freeSpace() async throws {
        let export = VideoExporting(job())
        export.target = folder.appending(path: "new/folder").path
        await export.lookAtDrive()
        #expect(export.freeBytes ?? 0 > 0)
        export.target = "/Volumes/\(UUID().uuidString)/videos"
        await export.lookAtDrive()
        #expect(export.freeBytes == nil, "nobody knows how much a drive has that isn't connected")
    }

    @Test("Playback and the picked frame go together, and at its end it can start again")
    func together() async throws {
        let queue = Queue(PretendService())
        let frames = try save([5, 6, 7, 9, 10])
        queue.frames.take(.init(version: "1", frames: frames, framesLeft: 0), of: JobID(1))
        let playback = queue.playback
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: 6)
        await playback.wait()
        queue.frames.pick(6)
        queue.followPlayback()
        #expect(queue.frames.picked == 6, "while it plays, the picked frame stays")
        playback.pause()
        await playback.go(toFrame: 9)
        queue.followPlayback()
        #expect(queue.frames.picked == 9)
        // For a missing frame, the one before is on screen.
        await playback.go(toFrame: 8)
        queue.followPlayback()
        #expect(queue.frames.picked == 7)
        await queue.followPick()
        #expect(playback.frame == 8, "it stays where it is")
        queue.frames.pick(10)
        await queue.followPick()
        #expect(playback.frame == 10)
        // The keys go on from the frame that plays, and one that came later isn't in the video.
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: nil)
        await playback.go(toFrame: 7)
        queue.step(by: 1)
        #expect(queue.frames.picked == 9 && !playback.isPlaying)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(40))
            queue.followPlayback()
        }
        #expect(queue.frames.picked == 9 && playback.frame == 9, "the pause doesn't take it back")
        let more = try save([5, 6, 7, 9, 10, 11])
        queue.frames.take(.init(version: "2", frames: more, framesLeft: 0), of: JobID(1))
        queue.frames.pick(11)
        await queue.followPick()
        #expect(!playback.isOpen)
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: 9)
        await playback.wait()
        playback.pause()
        await playback.go(toFrame: 9)
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: nil)
        for _ in 0..<100 where playback.isPlaying { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!playback.isPlaying && playback.frame == 10)
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: nil)
        #expect(playback.isPlaying && playback.frame == 5)
        playback.close()
    }

    @Test(
        "Closed at the last moment, playback doesn't open under another job",
        arguments: [5, 15, 25, 30, 35, 40, 45, 50, 60, 80])
    func closedLate(_ milliseconds: Int) async throws {
        let frames = try save(Array(1...4))
        let playback = Playback()
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: nil)
        let first = Task { await playback.wait() }
        try await Task.sleep(for: .milliseconds(milliseconds))
        playback.close()
        await first.value
        #expect(!playback.isOpen && !playback.isPlaying && playback.player.currentItem == nil)
    }

    @Test("Playback has every place of the shot at its time, and leaves nothing behind")
    func playback() async throws {
        let frames = try save([5, 6, 7, 9, 10])
        let playback = Playback()
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: 7)
        #expect(playback.isOpen && !playback.isReady && playback.count == 6)
        await playback.wait()
        #expect(playback.isReady && playback.problem == nil)
        playback.pause()
        await playback.go(to: 3)
        #expect(playback.frame == 8 && abs(playback.player.currentTime().seconds - 3.0 / 24) < 0.001)
        await playback.go(to: 99)
        #expect(playback.frame == 10)
        let file = try #require((playback.player.currentItem?.asset as? AVURLAsset)?.url)
        #expect(FileManager.default.fileExists(atPath: file.path))
        // The same frames again need no preparation.
        playback.play(frames, fps: 24, look: nil, audio: "", version: "1", from: nil)
        #expect(playback.isReady && playback.isPlaying)
        playback.close()
        #expect(!playback.isOpen && !FileManager.default.fileExists(atPath: file.path))
        playback.play([], fps: 24, look: nil, audio: "", version: "2", from: nil)
        #expect(playback.problem != nil && !playback.isOpen)
        // Closed while it prepares, it doesn't open later.
        playback.play(frames, fps: 24, look: nil, audio: "", version: "3", from: nil)
        playback.close()
        await playback.wait()
        #expect(!playback.isOpen && playback.problem == nil)
    }
}
