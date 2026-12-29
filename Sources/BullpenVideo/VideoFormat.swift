import AVFoundation
import Foundation

/// The videos that Bullpen can make, with what macOS has built in.
public enum VideoFormat: String, CaseIterable, Codable, Hashable, Sendable {
    case h264, hevc, prores

    public var title: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .prores: "ProRes 422 HQ"
        }
    }
    public var fileExtension: String { self == .prores ? "mov" : "mp4" }
    var fileType: AVFileType { self == .prores ? .mov : .mp4 }
    var codec: AVVideoCodecType {
        switch self {
        case .h264: .h264
        case .hevc: .hevc
        case .prores: .proRes422HQ
        }
    }
    /// How finely it stores colors. The frames are prepared to match.
    var bits: Int { self == .h264 ? 8 : 16 }

    /// What each pixel takes, in bits. Apple says so for ProRes. For the others it is chosen, high enough that grain and
    /// gradients of a render survive.
    private var bitsPerPixel: Double {
        switch self {
        case .h264: 0.32
        case .hevc: 0.2
        case .prores: 3.55
        }
    }

    func bitRate(_ size: VideoSize, _ rate: FrameRate) -> Double {
        Double(size.width * size.height) * rate.perSecond * bitsPerPixel
    }

    /// About how large the file gets. An estimate, because it depends on what the frames show.
    public func estimatedBytes(_ size: VideoSize, seconds: Double, _ rate: FrameRate, hasAudio: Bool) -> Int64
    {
        let audio = hasAudio ? (self == .prores ? 48_000 * 24 * 2 : 256_000) : 0
        return Int64((bitRate(size, rate) + Double(audio)) * seconds / 8)
    }

    func settings(_ size: VideoSize, _ rate: FrameRate) -> [String: Any] {
        var settings: [String: Any] = [
            AVVideoCodecKey: codec, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            // The frames are sRGB, and the video says so. Then it looks like the frames in every program that asks.
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        guard self != .prores else { return settings }
        settings[AVVideoCompressionPropertiesKey] =
            [
                AVVideoAverageBitRateKey: bitRate(size, rate),
                AVVideoExpectedSourceFrameRateKey: rate.perSecond,
                AVVideoProfileLevelKey: self == .hevc
                    ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : AVVideoProfileLevelH264HighAutoLevel,
                // Two seconds, so that players can jump around quickly.
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ] as [String: Any]
        return settings
    }
}

/// How large a video is, in pixels. Both sides are even, because these formats need that.
public struct VideoSize: Hashable, Codable, Sendable {
    public var width: Int
    public var height: Int

    /// The usual names, for the shorter side of a 16:9 picture.
    public enum Name: String, CaseIterable, Codable, Hashable, Sendable {
        case original
        case uhd = "4k"
        case hd = "1080p"
        case small = "720p"
        public var title: String { self == .original ? "As rendered" : self == .uhd ? "4K" : rawValue }
        var box: (width: Int, height: Int)? {
            switch self {
            case .original: nil
            case .uhd: (3840, 2160)
            case .hd: (1920, 1080)
            case .small: (1280, 720)
            }
        }
    }

    /// As large as fits the name, with the shape of the frames. An upright picture stands upright.
    public init(_ name: Name, frames: (width: Int, height: Int)) {
        var part = 1.0
        if let box = name.box {
            let isUpright = frames.height > frames.width
            let (width, height) = isUpright ? (box.height, box.width) : (box.width, box.height)
            part = min(
                Double(width) / Double(max(1, frames.width)), Double(height) / Double(max(1, frames.height)))
        }
        func even(_ value: Int) -> Int { max(2, Int((Double(value) * part / 2).rounded()) * 2) }
        (width, height) = (even(frames.width), even(frames.height))
    }
}

/// Frames for each second, exactly. 23.976 is 24,000 frames in 1001 seconds.
public struct FrameRate: Hashable, Codable, Sendable {
    public var frames: Int
    public var seconds: Int

    public init?(_ perSecond: Double) {
        guard perSecond.isFinite, 0.1...1000 ~= perSecond else { return nil }
        let whole = perSecond.rounded()
        if abs(perSecond - whole) < 0.0005 {
            (frames, seconds) = (Int(whole), 1)
        } else if abs(perSecond - perSecond.rounded(.up) * 1000 / 1001) < 0.005 {
            (frames, seconds) = (Int(perSecond.rounded(.up)) * 1000, 1001)
        } else {
            (frames, seconds) = (Int((perSecond * 1000).rounded()), 1000)
        }
    }
    public var perSecond: Double { Double(frames) / Double(seconds) }
    func time(_ frame: Int) -> CMTime { CMTime(value: Int64(frame * seconds), timescale: Int32(frames)) }
}
