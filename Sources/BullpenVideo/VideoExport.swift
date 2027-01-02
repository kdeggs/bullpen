import AVFoundation
import BullpenFrames
import BullpenPictures
import CoreGraphics
import Foundation
import Synchronization

/// Makes videos from finished frames, all of them in one go, so that each frame is read only once.
///
/// Every video is opened again and counted before it gets its name. Until then nothing of it is in the folder.
public struct VideoExport: Sendable {
    public struct Output: Hashable, Sendable {
        public var format: VideoFormat
        public var size: VideoSize
        public var file: URL
        public init(format: VideoFormat, size: VideoSize, file: URL) {
            (self.format, self.size, self.file) = (format, size, file)
        }
    }
    /// What is in a finished file, read back from it.
    public struct Made: Codable, Hashable, Sendable {
        public var file: String
        public var format: VideoFormat
        public var width: Int
        public var height: Int
        public var frames: Int
        public var seconds: Double
        public var audioSeconds: Double?
        public var bytes: Int64
    }
    public struct Failure: Error, Hashable, Sendable, CustomStringConvertible {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    /// The file of each frame of the video, one after the other. A frame that is held longer comes more than once.
    public var frames: [String]
    public var rate: FrameRate
    /// How the scene shows its light, for files such as OpenEXR.
    public var look: String?
    public var audio: String?
    public var outputs: [Output]
    /// Whether files that are there already make room.
    public var replaces = false
    /// Whether every frame is read in full first and has the size of the others. A picture that is incomplete opens as
    /// well, and is black from there on.
    public var checksFrames = true

    public init(
        frames: [String], rate: FrameRate, outputs: [Output], audio: String? = nil, look: String? = nil
    ) {
        (self.frames, self.rate, self.outputs, self.audio, self.look) = (frames, rate, outputs, audio, look)
    }

    public var seconds: Double { Double(frames.count) / rate.perSecond }

    /// - Parameter progress: Hears how many frames of the video are done, from any thread.
    public func run(progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> [Made] {
        guard !frames.isEmpty else { throw Failure("There are no frames to export") }
        guard Set(outputs.map(\.file)).count == outputs.count else {
            throw Failure("Two videos have the same name")
        }
        for output in outputs where !replaces && FileManager.default.fileExists(atPath: output.file.path) {
            throw Failure(
                "\(output.file.lastPathComponent) already exists. Choose another name, or allow Bullpen to replace it"
            )
        }
        if checksFrames {
            let stop = Stop()
            try await withTaskCancellationHandler {
                try await aside { try checkSizes(stop) }
            } onCancel: {
                stop.isAsked = true
            }
        }
        var writers: [Writer] = []
        do {
            for output in outputs {
                writers.append(try await Writer(output, rate, audio: audio, seconds: seconds))
            }
            try await write(writers, progress)
            var made: [Made] = []
            for writer in writers { made.append(try await writer.finish(frames: frames.count)) }
            try Task.checkCancellation()
            // All of them or none.
            for writer in writers { try writer.place(replacing: replaces) }
            for writer in writers { writer.tidy() }
            return made
        } catch {
            for writer in writers { writer.giveUp() }
            throw error
        }
    }

    /// Before anything is encoded, because it only reads the beginning of each file.
    private func checkSizes(_ stop: Stop) throws {
        var first: (width: Int, height: Int)?
        for path in Set(frames).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            guard !stop.isAsked else { throw CancellationError() }
            // A file that can't be opened is reported later, along with the reason.
            guard let size = PictureFile.size(path) else { continue }
            if let first, first != size {
                let name = (path as NSString).lastPathComponent
                throw Failure(
                    "\(name) is \(size.width) × \(size.height), and the frames before it are \(first.width) × \(first.height). Render it again in the same size, or leave it out"
                )
            }
            first = size
        }
    }

    private struct Ready: @unchecked Sendable { var buffers: [CVPixelBuffer] }

    private func write(_ writers: [Writer], _ progress: @escaping @Sendable (Int) -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Beside the pictures, because a file has both in turns, and one waits for the other.
            for writer in writers { group.addTask { try await writer.writeAudio() } }
            group.addTask {
                // Reading takes longest, so a few are read ahead. A 4K frame takes 66 MB while it waits.
                // Larger ones wait in smaller numbers.
                let size = frames.first.flatMap(PictureFile.size) ?? (width: 3840, height: 2160)
                // Light takes four times as much as a picture while it gets its colors.
                let isLight = frames.first?.lowercased().hasSuffix(".exr") == true
                let memory = size.width * size.height * 8 * ((isLight ? 4 : 1) + writers.count)
                let ahead = max(
                    1, min(6, ProcessInfo.processInfo.activeProcessorCount / 2, 800_000_000 / max(1, memory)))
                var reading: [(path: String, task: Task<Ready, any Error>)] = []
                var next = 0
                defer { for one in reading { one.task.cancel() } }
                for number in frames.indices {
                    while next < frames.count, next < number + ahead {
                        let path = frames[next]
                        if let last = reading.last, last.path == path {
                            reading.append(last)
                        } else {
                            reading.append((path, Task { try await aside { try read(path, for: writers) } }))
                        }
                        next += 1
                    }
                    let ready = try await reading.removeFirst().task.value
                    for (writer, buffer) in zip(writers, ready.buffers) {
                        try await writer.append(buffer, at: rate.time(number))
                    }
                    progress(number + 1)
                }
                for writer in writers { writer.endFrames() }
            }
            try await group.waitForAll()
        }
        // Only now, because nothing can be added after the end.
        for writer in writers { writer.end(at: rate.time(frames.count)) }
    }

    private func read(_ path: String, for writers: [Writer]) throws -> Ready {
        try autoreleasepool {
            let bits = outputs.map(\.format.bits).max() ?? 8
            let file = URL(filePath: path)
            func savedAt() -> Date? {
                try? URL(filePath: path).resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
            }
            let before = savedAt()
            if checksFrames {
                do throws(FrameProblem) { _ = try FrameFile.read(file) } catch {
                    throw Failure("\(error.description). Render it again, or leave it out")
                }
            }
            guard
                let image = PictureFile.open(path, look: look, bits: bits)
                    ?? (checksFrames ? nil : Self.black)
            else {
                throw Failure("\((path as NSString).lastPathComponent) can't be opened")
            }
            let ready = Ready(buffers: try writers.map { try $0.buffer(of: image) })
            // macOS may read parts of the picture only when it is drawn.
            guard !checksFrames || savedAt() == before else {
                throw Failure(
                    "\(file.lastPathComponent) was changed during the export. Export the video again")
            }
            return ready
        }
    }

    /// Stands in for a frame that can't be opened, where that is better than no video.
    private static let black = CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
        .makeImage()

    // MARK: Files

    /// The frames of a video, with what stands in for the ones that are missing: the frame before, or at the start the
    /// first one there is.
    public static func places(_ wanted: some Sequence<Int>, in files: [Int: String]) -> (
        files: [String], missing: [Int]
    ) {
        var (places, missing): ([String?], [Int]) = ([], [])
        for frame in wanted {
            if files[frame] == nil { missing.append(frame) }
            places.append(files[frame] ?? places.last ?? nil)
        }
        guard let first = places.compactMap(\.self).first else { return ([], missing) }
        return (places.map { $0 ?? first }, missing)
    }
}

/// Work that waits, on a thread of its own. The few threads that asynchronous code shares are the same ones that macOS
/// needs to read and encode, so if they all wait, nothing ever goes on.
private func aside<Value>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
    let answer = await withCheckedContinuation { (continuation: CheckedContinuation<Handed<Value>, Never>) in
        Thread.detachNewThread { continuation.resume(returning: Handed(value: Result { try work() })) }
    }
    return try answer.value.get()
}
/// Goes from one thread to one other, and nobody uses it on both.
private struct Handed<Value>: @unchecked Sendable { var value: Result<Value, any Error> }

private final class Stop: Sendable {
    private let state = Mutex(false)
    var isAsked: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

/// One file on its way.
private final class Writer: @unchecked Sendable {
    private let output: VideoExport.Output
    private let folder: URL
    private let part: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var audio: (input: AVAssetWriterInput, reader: AVAssetReader, source: AVAssetReaderTrackOutput)?

    init(_ output: VideoExport.Output, _ rate: FrameRate, audio path: String?, seconds: Double) async throws {
        self.output = output
        let target = output.file.deletingLastPathComponent()
        do {
            // The first folder of a drive that isn't connected would end up on the Mac's own drive.
            let parts = target.pathComponents
            if parts.count > 2, parts[1] == "Volumes",
                !FileManager.default.fileExists(atPath: "/Volumes/\(parts[2])")
            {
                throw VideoExport.Failure("The drive \(parts[2]) isn't connected")
            }
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            guard access(target.path, W_OK) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            // On the same drive, so that the finished file only has to change its place.
            folder = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: output.file, create: true
            )
        } catch let failure as VideoExport.Failure {
            throw failure
        } catch {
            throw VideoExport.Failure(
                "Nothing can be saved in \(target.lastPathComponent): \(error.localizedDescription)")
        }
        let made = folder
        var isReady = false
        defer { if !isReady { try? FileManager.default.removeItem(at: made) } }
        part = folder.appending(path: output.file.lastPathComponent)
        writer = try AVAssetWriter(outputURL: part, fileType: output.format.fileType)
        writer.shouldOptimizeForNetworkUse = true
        // A clock that every frame fits into, and fine enough for the audio. The usual one rounds the length.
        writer.movieTimeScale = CMTimeScale(rate.frames * ((48_000 + rate.frames - 1) / rate.frames))
        video = AVAssetWriterInput(
            mediaType: .video, outputSettings: output.format.settings(output.size, rate))
        video.expectsMediaDataInRealTime = false
        video.mediaTimeScale = CMTimeScale(rate.frames)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: video,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: output.format.bits == 8
                    ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_64RGBALE,
                kCVPixelBufferWidthKey as String: output.size.width,
                kCVPixelBufferHeightKey as String: output.size.height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])
        guard writer.canAdd(video) else {
            throw VideoExport.Failure("This Mac can't make \(output.format.title)")
        }
        writer.add(video)
        if let path { try await prepareAudio(path, seconds) }
        guard writer.startWriting() else { throw problem() }
        writer.startSession(atSourceTime: .zero)
        isReady = true
    }

    private func problem() -> VideoExport.Failure {
        .init(
            "\(output.format.title): \(writer.error?.localizedDescription ?? "macOS doesn't say what is wrong")"
        )
    }

    // MARK: Frames

    /// The picture in the size and with the depth of the video.
    func buffer(of image: CGImage) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == 0,
            let buffer = made
        else { throw writer.status == .failed ? problem() : VideoExport.Failure("There isn't enough memory") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let isDeep = output.format.bits == 16
        let info =
            isDeep
            ? CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            : CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let size = output.size
        guard
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: size.width, height: size.height,
                bitsPerComponent: isDeep ? 16 : 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)
        else { throw VideoExport.Failure("There isn't enough memory") }
        // Transparent parts are black, as in most players, and so is what a frame with another shape leaves free.
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        let part = min(Double(size.width) / Double(image.width), Double(size.height) / Double(image.height))
        let (width, height) = (Double(image.width) * part, Double(image.height) * part)
        // Sides are rounded to even numbers. A line at the edge for that would be seen, and one part in a thousand isn't.
        let fits = abs(width - Double(size.width)) < 2 && abs(height - Double(size.height)) < 2
        let place =
            fits
            ? CGRect(x: 0, y: 0, width: size.width, height: size.height)
            : CGRect(
                x: (Double(size.width) - width) / 2, y: (Double(size.height) - height) / 2, width: width,
                height: height)
        context.interpolationQuality =
            image.width == size.width && image.height == size.height ? .none : .high
        context.draw(image, in: place)
        return buffer
    }

    private func waitUntilReady(_ input: AVAssetWriterInput) async throws {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw problem() }
            try await Task.sleep(for: .milliseconds(2))
        }
        try Task.checkCancellation()
    }

    func append(_ buffer: CVPixelBuffer, at time: CMTime) async throws {
        try await waitUntilReady(video)
        guard adaptor.append(buffer, withPresentationTime: time) else { throw problem() }
    }

    func endFrames() { video.markAsFinished() }
    /// Without this, the last frame would have no length.
    func end(at time: CMTime) { writer.endSession(atSourceTime: time) }

    // MARK: Audio

    private func prepareAudio(_ path: String, _ seconds: Double) async throws {
        let name = (path as NSString).lastPathComponent
        let asset = AVURLAsset(
            url: URL(filePath: path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
            let format = try await track.load(.formatDescriptions).first?.audioStreamBasicDescription
        else { throw VideoExport.Failure("\(name) has no audio that macOS can read") }
        let channels = max(1, min(2, Int(format.mChannelsPerFrame)))
        let isMovie = output.format == .prores
        // Movies for editing keep the audio as it is. The others have one of the two rates that every player and every
        // encoder knows, whichever divides evenly.
        let divides = format.mSampleRate.truncatingRemainder(dividingBy: 11_025) == 0
        let rate = isMovie ? format.mSampleRate : divides ? 44_100 : 48_000
        let source = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: CMTimeScale(rate)))
        guard reader.canAdd(source) else { throw VideoExport.Failure("\(name) can't be read") }
        reader.add(source)
        var settings: [String: Any] = [AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]
        if isMovie {
            settings.merge([
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ]) { $1 }
        } else {
            settings.merge([AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 128_000 * channels]) {
                $1
            }
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw VideoExport.Failure("\(name) doesn't fit into \(output.format.title)")
        }
        writer.add(input)
        guard reader.startReading() else {
            throw VideoExport.Failure("\(name): \(reader.error?.localizedDescription ?? "it can't be read")")
        }
        audio = (input, reader, source)
    }

    func writeAudio() async throws {
        guard let audio else { return }
        defer { audio.input.markAsFinished() }
        while let sample = try await aside({ [self] in self.audio?.source.copyNextSampleBuffer() }) {
            try await waitUntilReady(audio.input)
            guard audio.input.append(sample) else { throw problem() }
        }
        if audio.reader.status == .failed {
            throw VideoExport.Failure(
                "The audio: \(audio.reader.error?.localizedDescription ?? "it can't be read")")
        }
    }

    // MARK: The end

    func finish(frames: Int) async throws -> VideoExport.Made {
        await writer.finishWriting()
        guard writer.status == .completed else { throw problem() }
        let made = try await check()
        let size = output.size
        guard made.frames == frames, made.width == size.width, made.height == size.height else {
            throw VideoExport.Failure(
                "\(output.file.lastPathComponent) didn't come out right: \(made.frames) of \(frames) frames, \(made.width) × \(made.height)"
            )
        }
        return made
    }

    private var before: URL { folder.appending(path: "before") }
    private var isPlaced = false
    func place(replacing: Bool) throws {
        let files = FileManager.default
        do {
            if replacing, files.fileExists(atPath: output.file.path) {
                try files.moveItem(at: output.file, to: before)
            }
            try files.moveItem(at: part, to: output.file)
            isPlaced = true
        } catch CocoaError.fileWriteFileExists {
            throw VideoExport.Failure(
                "\(output.file.lastPathComponent) already exists. Choose another name, or allow Bullpen to replace it"
            )
        } catch {
            throw VideoExport.Failure(
                "\(output.file.lastPathComponent) can't be saved: \(error.localizedDescription)")
        }
    }
    func tidy() { try? FileManager.default.removeItem(at: folder) }

    /// Reads the whole file once more, instead of trusting what was meant to be in it.
    private func check() async throws -> VideoExport.Made {
        let asset = AVURLAsset(url: part, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoExport.Failure("\(output.file.lastPathComponent) has no image")
        }
        let (size, range) = try await track.load(.naturalSize, .timeRange)
        let reader = try AVAssetReader(asset: asset)
        let samples = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        samples.alwaysCopiesSampleData = false
        reader.add(samples)
        struct Parts: @unchecked Sendable {
            var reader: AVAssetReader
            var samples: AVAssetReaderTrackOutput
        }
        let parts = Parts(reader: reader, samples: samples)
        let stop = Stop()
        let frames = try await withTaskCancellationHandler {
            try await aside {
                parts.reader.startReading()
                var frames = 0
                while !stop.isAsked, let sample = parts.samples.copyNextSampleBuffer() {
                    frames += sample.numSamples
                }
                return frames
            }
        } onCancel: {
            // Only a flag, because a reader must not be cancelled from outside before it has started.
            stop.isAsked = true
        }
        try Task.checkCancellation()
        guard reader.status == .completed else {
            throw VideoExport.Failure("\(output.file.lastPathComponent) can't be read to its end")
        }
        var made = VideoExport.Made(
            file: output.file.path(percentEncoded: false), format: output.format, width: Int(size.width),
            height: Int(size.height), frames: frames, seconds: range.duration.seconds,
            bytes: Int64((try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            made.audioSeconds = try await audio.load(.timeRange).duration.seconds
        }
        return made
    }

    func giveUp() {
        audio?.reader.cancelReading()
        if writer.status == .writing { writer.cancelWriting() }
        let files = FileManager.default
        if isPlaced { try? files.removeItem(at: output.file) }
        if files.fileExists(atPath: before.path) {
            // Better a folder left over than the video from before gone.
            do { try files.moveItem(at: before, to: output.file) } catch { return }
        }
        tidy()
    }
}

/// What is known about an audio file before it is used.
public struct AudioFacts: Hashable, Sendable {
    public var seconds: Double
    public var sampleRate: Double
    public var channels: Int

    public static func read(_ path: String) async -> AudioFacts? {
        let asset = AVURLAsset(
            url: URL(filePath: path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
            let format = try? await track.load(.formatDescriptions).first?.audioStreamBasicDescription,
            // A movie can go on after its audio.
            let length = try? await track.load(.timeRange).end.seconds
        else { return nil }
        return AudioFacts(
            seconds: length, sampleRate: format.mSampleRate, channels: Int(format.mChannelsPerFrame))
    }

    /// The loudest moment in each of some equal parts, from 0 to 1, to draw it.
    public static func levels(_ path: String, parts: Int) async -> [Float]? {
        guard let file = try? AVAudioFile(forReading: URL(filePath: path)), file.length > 0, parts > 0,
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536)
        else { return nil }
        var (levels, place) = ([Float](repeating: 0, count: parts), Int64(0))
        while place < file.length, (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 {
            guard let channels = buffer.floatChannelData, !Task.isCancelled else { return nil }
            for channel in 0..<Int(file.processingFormat.channelCount) {
                for sample in stride(from: 0, to: Int(buffer.frameLength), by: 4) {
                    let part = min(parts - 1, Int((place + Int64(sample)) * Int64(parts) / file.length))
                    levels[part] = max(levels[part], abs(channels[channel][sample]))
                }
            }
            place += Int64(buffer.frameLength)
        }
        return levels.map { min(1, $0) }
    }
}
