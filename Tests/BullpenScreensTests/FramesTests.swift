import BullpenCore
import BullpenProtocol
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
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
            frame(3) { $0.tries = 2 }, frame(4) { ($0.flags, $0.change) = ([.init(.jump)], 0.5) }, frame(5),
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
        #expect(list.picked == 4, "the picture doesn't change under somebody's eyes")
        list.move(by: -1)
        #expect(list.picked == 1)
        list.pick(99)
        #expect(list.picked == 1)
        // Another job begins with its own.
        list.take(.init(version: "9", frames: [frame(7)], framesLeft: 0), of: JobID(2))
        #expect(list.picked == 7 && list.filter == .all)
        list.take(.init(version: "10", frames: [], framesLeft: 0), of: JobID(2))
        #expect(list.picked == nil && list.current == nil)
        list.move(by: 1)
    }

    @Test(
        "Timecodes",
        arguments: [(809, 24.0, "00:00:33:17"), (0, 25, "00:00:00:00"), (90_061, 25, "01:00:02:11")])
    func timecode(_ frame: Int, _ fps: Double, _ text: String) {
        #expect(FrameList.timecode(frame, fps: fps) == text)
        #expect(FrameList.timecode(frame, fps: nil) == nil && FrameList.timecode(-1, fps: 24) == nil)
    }

    @Test("A check that nobody has made yet doesn't pass")
    func checks() {
        let job = JobReport(
            job: JobID(1), name: "Shot", state: .finished, submittedBy: "You", addedAt: Date(), command: ["x"]
        )
        func results(_ frame: FramesAsk.Frame, isSeen: Bool = true) -> [String: Bool?] {
            Dictionary(
                uniqueKeysWithValues: FrameFacts.checks(frame, job, isSeen: isSeen).map {
                    ($0.name, $0.isGood)
                })
        }
        #expect(results(frame(1)).values.allSatisfy { $0 == true })
        let unseen = results(frame(1), isSeen: false)
        #expect(
            unseen["Not empty or a solid color"] == .some(nil)
                && unseen["Rendered from the current scene"] == true)
        let bad = results(
            frame(1) { ($0.flags, $0.isChecked) = ([.init(.oneColor), .init(.slow, "1:41")], false) })
        #expect(
            bad["Not empty or a solid color"] == false && bad["Render time beside adjacent frames"] == false)
        #expect(bad["Read back in full"] == .some(nil))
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
        let opened = try #require(Pictures.open(file.path))
        #expect(opened.width == 211 && opened.height == 119)
        for spot in [UnitPoint.center, .topLeading, .bottomTrailing, UnitPoint(x: 0.2, y: 0.9)] {
            let part = FullFrame.part(of: opened, around: spot, 60, 40)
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
            FullFrame.part(of: opened, around: .center, 900, 900)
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
