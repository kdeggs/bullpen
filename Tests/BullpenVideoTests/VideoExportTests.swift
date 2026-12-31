import AVFoundation
import BullpenFrames
import BullpenPictures
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import BullpenVideo

/// The pictures say themselves which frame they are, and the audio when it was, so that mistakes show.
@Suite("Making videos")
final class VideoExportTests {
    private let folder = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    static let colors: [(Double, Double, Double)] = [
        (0.82, 0.12, 0.1), (0.1, 0.55, 0.2), (0.12, 0.2, 0.75), (0.5, 0.5, 0.5), (0.9, 0.75, 0.55),
    ]

    /// Five fields of color, and below them the frame number as eight black or white squares.
    private func frame(_ number: Int, width: Int = 320, height: Int = 180) throws -> String {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 16, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
        for (index, color) in Self.colors.enumerated() {
            context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
            context.fill(
                CGRect(x: index * width / 5, y: height / 2, width: width / 5 + 1, height: height / 2))
        }
        for bit in 0..<8 {
            context.setFillColor(gray: number >> bit & 1 == 1 ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: bit * width / 8, y: 0, width: width / 8 + 1, height: height / 2))
        }
        let file = folder.appending(path: String(format: "f_%04d.png", number))
        let made = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(made, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(made))
        return file.path
    }
    /// A tone of 440 Hz that starts at a moment and goes on to the end.
    private func audio(seconds: Double, toneAt: Double, rate: Double = 48_000, channels: UInt32 = 2) throws
        -> String
    {
        let file = folder.appending(path: "audio-\(seconds)-\(rate).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        let count = AVAudioFrameCount(seconds * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
        buffer.frameLength = count
        for place in 0..<Int(count) {
            let time = Double(place) / rate
            let value = time < toneAt ? 0 : Float(0.5 * sin(2 * .pi * 440 * time))
            for channel in 0..<Int(channels) { buffer.floatChannelData![channel][place] = value }
        }
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
        return file.path
    }

    /// Every frame of a video as a player would show it, with 8 bits.
    private func played(_ file: String) async throws -> [(number: Int, time: Double, colors: [SIMD3<Double>])]
    {
        let asset = AVURLAsset(url: URL(filePath: file))
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var found: [(Int, Double, [SIMD3<Double>])] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let (width, height, row) = (
                CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer),
                CVPixelBufferGetBytesPerRow(buffer)
            )
            let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            func color(_ x: Double, _ y: Double) -> SIMD3<Double> {
                let pixel = bytes + Int(y * Double(height)) * row + Int(x * Double(width)) * 4
                return SIMD3(Double(pixel[2]), Double(pixel[1]), Double(pixel[0]))
            }
            let bits = (0..<8).map { color((Double($0) + 0.5) / 8, 0.75).x > 128 ? 1 << $0 : 0 }.reduce(0, +)
            found.append(
                (
                    bits, sample.presentationTimeStamp.seconds,
                    (0..<5).map { color((Double($0) + 0.5) / 5, 0.25) }
                ))
        }
        #expect(reader.status == .completed)
        return found
    }
    private func toneStart(_ file: String) async throws -> Double? {
        let asset = AVURLAsset(url: URL(filePath: file))
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
                AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 48_000,
            ])
        reader.add(output)
        reader.startReading()
        while let sample = output.copyNextSampleBuffer() {
            guard let data = sample.dataBuffer else { continue }
            var values = [Float](repeating: 0, count: data.dataLength / 4)
            _ = values.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(
                    data, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }
            if let place = values.firstIndex(where: { abs($0) > 0.05 }) {
                return sample.presentationTimeStamp.seconds + Double(place) / 48_000
            }
        }
        return nil
    }

    @Test("Frames, length, size, colors and audio are right in every format", arguments: VideoFormat.allCases)
    func right(_ format: VideoFormat) async throws {
        let rate = try #require(FrameRate(24))
        let frames = try (1...48).map { try frame($0) }
        let sound = try audio(seconds: 3, toneAt: 1)
        for (name, width, height) in [(VideoSize.Name.original, 320, 180), (.small, 1280, 720)] {
            let size = VideoSize(name, frames: (320, 180))
            #expect(size.width == width && size.height == height)
            let file = folder.appending(path: "out/\(format)-\(name).\(format.fileExtension)")
            let export = VideoExport(
                frames: frames, rate: rate, outputs: [.init(format: format, size: size, file: file)],
                audio: sound)
            let made = try #require(try await export.run().first)
            #expect(made.frames == 48 && made.width == width && made.height == height)
            #expect(abs(made.seconds - 2) < 0.001 && abs((made.audioSeconds ?? 0) - 2) < 0.03, "\(made)")
            let played = try await played(file.path)
            #expect(played.map(\.number) == Array(1...48))
            for (index, one) in played.enumerated() { #expect(abs(one.time - Double(index) / 24) < 0.0005) }
            for (color, wanted) in zip(played[20].colors, Self.colors) {
                let off = simd_abs(color - SIMD3(wanted.0, wanted.1, wanted.2) * 255)
                #expect(off.max() < 4, "\(color) instead of \(wanted), \(format) \(name)")
            }
            let start = try #require(try await toneStart(file.path))
            #expect(abs(start - 1) < 0.03, "the tone starts at \(start)")
        }
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "out").path).count == 2
        )
    }

    private func plan(
        _ numbers: [Int], wanted: ClosedRange<Int>, rate: Double = 24, _ choices: String = "h264"
    ) throws
        -> ExportPlan
    {
        for number in numbers { _ = try frame(number) }
        let sequence = try #require(FrameSequence.all(in: folder.path)?.first)
        let rate = try #require(FrameRate(rate))
        return ExportPlan(
            folder: folder.path, sequence: sequence, wanted: Array(wanted), rate: rate,
            choices: choices.split(separator: ",").compactMap { ExportPlan.Choice(typed: String($0)) },
            target: folder.appending(path: "out").path, name: "shot")
    }

    @Test("The frame before stands in for a missing one, but only if somebody wants that")
    func missing() async throws {
        var plan = try plan([2, 3, 5], wanted: 1...6)
        #expect(plan.missing == [1, 4, 6])
        #expect(
            plan.repeats.map(\.frame) == [2, 3, 5] && plan.repeats.map { "\($0.for)" } == ["1", "4", "6"])
        #expect(throws: VideoExport.Failure.self) { _ = try plan.export() }
        plan.repeatsMissing = true
        let made = try await plan.export().run()
        #expect(made.map(\.frames) == [6])
        #expect(try await played(made[0].file).map(\.number) == [2, 2, 3, 3, 5, 5])
        #expect(made[0].file.hasSuffix("/out/shot-h264.mp4"))
    }

    @Test("Longer audio is trimmed or the last frame waits for it, and shorter audio needs neither")
    func audioLength() async throws {
        var plan = try plan(Array(1...24), wanted: 1...24, "h264,prores:720p")
        plan.audio = try audio(seconds: 1.5, toneAt: 0)
        plan.audioFacts = await AudioFacts.read(plan.audio!)
        #expect(plan.audioFacts == AudioFacts(seconds: 1.5, sampleRate: 48_000, channels: 2))
        #expect(abs(try #require(plan.audioExcess) - 0.5) < 0.001)
        #expect(throws: VideoExport.Failure.self) { _ = try plan.export() }
        plan.audioEnd = .hold
        for made in try await plan.export().run() {
            #expect(
                made.frames == 36 && abs(made.seconds - 1.5) < 0.001 && abs(made.audioSeconds! - 1.5) < 0.03)
            #expect(try await played(made.file).suffix(13).map(\.number) == Array(repeating: 24, count: 13))
        }
        plan.audioEnd = .trim
        let again = try plan.export()
        await #expect(throws: VideoExport.Failure.self) { try await again.run() }
        plan.replaces = true
        for made in try await plan.export().run() {
            #expect(made.frames == 24 && abs(made.audioSeconds! - 1) < 0.03)
        }
        plan.audio = try audio(seconds: 0.5, toneAt: 0)
        plan.audioFacts = await AudioFacts.read(plan.audio!)
        plan.audioEnd = nil
        #expect(plan.audioExcess == nil)
        #expect(
            try await plan.export().run().allSatisfy { $0.frames == 24 && abs($0.audioSeconds! - 0.5) < 0.03 }
        )
        let levels = try #require(await AudioFacts.levels(plan.audio!, parts: 10))
        #expect(levels.count == 10 && levels.allSatisfy { abs($0 - 0.5) < 0.02 })
    }

    @Test(
        "Audio of every usual rate goes into every format",
        arguments: [(8_000.0, 1), (22_050, 1), (32_000, 2), (44_100, 2), (88_200, 1), (96_000, 2)])
    func audioRates(_ rate: Double, _ channels: UInt32) async throws {
        var plan = try plan(Array(1...24), wanted: 1...24, "h264,hevc,prores")
        plan.audio = try audio(seconds: 1, toneAt: 0.5, rate: rate, channels: channels)
        plan.audioFacts = await AudioFacts.read(plan.audio!)
        for made in try await plan.export().run() {
            #expect(abs(made.audioSeconds! - 1) < 0.03, "\(made.format)")
            let start = try #require(try await toneStart(made.file))
            #expect(abs(start - 0.5) < 0.03, "\(made.format): \(start)")
        }
    }

    @Test("Many exports with audio at once don't wait for each other", .timeLimit(.minutes(1)))
    func manyAtOnce() async throws {
        var plan = try plan(Array(1...24), wanted: 1...24, "h264,hevc,prores")
        plan.audio = try audio(seconds: 1, toneAt: 0)
        plan.audioFacts = await AudioFacts.read(plan.audio!)
        try await withThrowingTaskGroup(of: Int.self) { [plan] group in
            for number in 0..<16 {
                group.addTask {
                    var one = plan
                    one.name = "shot \(number)"
                    return try await one.export().run().count
                }
            }
            for try await count in group { #expect(count == 3) }
        }
    }

    @Test("A single frame with audio works every time")
    func shortest() async throws {
        var plan = try plan([1], wanted: 1...1, "h264")
        plan.audio = try audio(seconds: 1, toneAt: 0)
        (plan.audioFacts, plan.audioEnd) = (await AudioFacts.read(plan.audio!), .trim)
        for number in 0..<30 {
            plan.name = "one \(number)"
            #expect(try await plan.export().run().map(\.frames) == [1])
        }
    }

    @Test("Nothing is left behind and nothing is overwritten when it can't be finished")
    func failures() async throws {
        let plan = try plan(Array(1...30), wanted: 1...30, "h264,hevc,prores")
        try Data("no picture".utf8).write(to: folder.appending(path: "f_0020.png"))
        let error = await #expect(throws: VideoExport.Failure.self) { try await plan.export().run() }
        #expect(error?.description.contains("f_0020.png is damaged") == true, "\(error?.description ?? "")")
        func names() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "out").path)
        }
        #expect(try names().isEmpty)
        _ = try frame(20)
        try Data("mine".utf8).write(to: plan.file(.init(.hevc, .original)))
        await #expect(throws: VideoExport.Failure.self) { try await plan.export().run() }
        #expect(try names() == ["shot-hevc.mp4"])
        #expect(try String(contentsOf: plan.file(.init(.hevc, .original)), encoding: .utf8) == "mine")
        var other = plan
        other.name = "second"
        let export = try other.export()
        let task = Task { try await export.run { if $0 == 5 { withUnsafeCurrentTask { $0?.cancel() } } } }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(try names() == ["shot-hevc.mp4"])
    }

    @Test("A frame that is incomplete or of another size ends up in no video", arguments: ["cut", "size"])
    func wrongFrames(_ what: String) async throws {
        let plan = try plan(Array(1...30), wanted: 1...30, "h264")
        let file = folder.appending(path: "f_0012.png")
        if what == "size" {
            _ = try frame(12, width: 160, height: 90)
        } else {
            let data = try Data(contentsOf: file)
            try data.prefix(data.count * 2 / 3).write(to: file)
        }
        let error = await #expect(throws: VideoExport.Failure.self) { try await plan.export().run() }
        #expect(
            error?.description.hasPrefix(
                what == "size"
                    ? "f_0012.png is 160 × 90, and the frames before it are 320 × 180"
                    : "f_0012.png is incomplete")
                == true, "\(error?.description ?? "")")
    }

    @Test("Several videos arrive together or not at all, and a replaced one comes back")
    func together() async throws {
        var plan = try plan(Array(1...12), wanted: 1...12, "h264,hevc")
        let (one, other) = (plan.file(.init(.h264, .original)), plan.file(.init(.hevc, .original)))
        try FileManager.default.createDirectory(
            at: one.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: one)
        plan.replaces = true
        // Somebody else needs the second name while the videos are made.
        let export = try plan.export()
        let folder = other.deletingLastPathComponent()
        await #expect(throws: VideoExport.Failure.self) {
            try await export.run { number in
                // Nothing can be moved over a folder that can't be moved away.
                if number == 12 {
                    try? FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
                }
                if number == 12 { chflags(other.path, UInt32(UF_IMMUTABLE)) }
            }
        }
        chflags(other.path, 0)
        #expect(try String(contentsOf: one, encoding: .utf8) == "mine")
        #expect(
            try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == [
                "shot-h264.mp4", "shot-hevc.mp4",
            ])
        plan.replaces = false
        plan.target = "/Volumes/\(UUID().uuidString)/videos"
        let gone = await #expect(throws: VideoExport.Failure.self) { try await plan.export().run() }
        #expect(gone?.description.contains("isn't connected") == true)
        plan.target = "/System/videos"
        let locked = await #expect(throws: VideoExport.Failure.self) { try await plan.export().run() }
        #expect(locked?.description.hasPrefix("Nothing can be saved in videos") == true)
    }

    @Test("A video is as long as its frames, also at rates that don't fit a second")
    func exactLength() async throws {
        var plan = try plan(Array(1...25), wanted: 1...25, "h264")
        plan.rate = FrameRate(23.976)!
        let made = try await plan.export().run()
        #expect(abs(made[0].seconds - 25.0 * 1001 / 24000) < 0.0001)
        let whole = try await AVURLAsset(url: URL(filePath: made[0].file)).load(.duration).seconds
        #expect(abs(whole - 25.0 * 1001 / 24000) < 0.0001, "\(whole)")
    }

    @Test("Cancelled at any moment, also while the files are read back, it leaves what was there before")
    func cancelAnywhere() async throws {
        var plan = try plan(Array(1...12), wanted: 1...12, "h264,hevc")
        plan.replaces = true
        let files = [plan.file(.init(.h264, .original)), plan.file(.init(.hevc, .original))]
        let folder = files[0].deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for wait in stride(from: 0, through: 60, by: 2) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
                try Data("mine".utf8).write(to: file)
            }
            let export = try plan.export()
            // Counted from the last frame, because what comes after it is short.
            let (ended, end) = AsyncStream<Void>.makeStream()
            let task = Task { try await export.run { if $0 == 12 { end.finish() } } }
            for await _ in ended {}
            try await Task.sleep(for: .milliseconds(wait))
            task.cancel()
            let isDone = (try? await task.value) != nil
            for file in files {
                #expect((try Data(contentsOf: file) == Data("mine".utf8)) == !isDone, "\(wait) ms")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        }
    }

    @Test("Light from OpenEXR files goes through the look of the scene, and HEVC keeps more than 8 bits")
    func depth() async throws {
        // A gradient that needs more than 256 steps.
        let context = CGContext(
            data: nil, width: 1920, height: 64, bitsPerComponent: 16, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
        for x in 0..<1920 {
            context.setFillColor(gray: 0.4 + 0.1 * Double(x) / 1920, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 1, height: 64))
        }
        let file = folder.appending(path: "g_0001.png")
        let made = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(made, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(made))
        for (format, least) in [(VideoFormat.hevc, 60), (.prores, 60)] {
            let output = folder.appending(path: "deep.\(format.fileExtension)")
            _ = try await VideoExport(
                frames: Array(repeating: file.path, count: 8), rate: FrameRate(24)!,
                outputs: [.init(format: format, size: .init(.original, frames: (1920, 64)), file: output)]
            ).run()
            let asset = AVURLAsset(url: output)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: asset)
            let samples = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String:
                        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                ])
            reader.add(samples)
            reader.startReading()
            let buffer = try #require(samples.copyNextSampleBuffer()?.imageBuffer)
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let row = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt16.self)
            // A tenth of the range is 88 steps with 10 bits, and 22 with 8.
            #expect(Set((0..<1920).map { row[$0] >> 6 }).count > least, "\(format)")
            let format = try #require(try await track.load(.formatDescriptions).first)
            let transfer = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            #expect(transfer as? String == kCMFormatDescriptionTransferFunction_sRGB as String)
        }
    }

    @Test("Rates are exact, and sizes keep the shape of the frames")
    func numbers() {
        #expect(FrameRate(24).map { [$0.frames, $0.seconds] } == [24, 1])
        #expect(FrameRate(23.976).map { [$0.frames, $0.seconds] } == [24000, 1001])
        #expect(FrameRate(24000.0 / 1001).map { [$0.frames, $0.seconds] } == [24000, 1001])
        #expect(FrameRate(29.97).map { [$0.frames, $0.seconds] } == [30000, 1001])
        #expect(FrameRate(12.5).map { [$0.frames, $0.seconds] } == [12500, 1000])
        #expect(FrameRate(0) == nil && FrameRate(.nan) == nil)
        func size(_ name: VideoSize.Name, _ width: Int, _ height: Int) -> [Int] {
            let size = VideoSize(name, frames: (width, height))
            return [size.width, size.height]
        }
        #expect(size(.hd, 3840, 2160) == [1920, 1080] && size(.original, 1921, 1081) == [1922, 1082])
        #expect(size(.hd, 4096, 1716) == [1920, 804] && size(.hd, 1080, 1920) == [1080, 1920])
        #expect(size(.small, 1000, 1000) == [720, 720])
        #expect(ExportPlan.Choice(typed: "HEVC:4k") == .init(.hevc, .uhd))
        #expect(ExportPlan.Choice(typed: "prores")?.typed == "prores")
        #expect(ExportPlan.Choice(typed: "h264:900p") == nil && ExportPlan.Choice(typed: "avi") == nil)
    }
}
