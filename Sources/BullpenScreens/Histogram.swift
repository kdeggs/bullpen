import CoreGraphics
import SwiftUI

/// How often each brightness occurs in a picture, for red, green and blue.
struct Histogram: Equatable, Sendable {
    static let steps = 64
    /// From dark to light. The most common one of all three colors is 1.
    var red: [Double]
    var green: [Double]
    var blue: [Double]

    /// How much of the picture is dark, medium and bright, from 0 to 1.
    var shares: [Double]

    init?(_ image: CGImage) {
        let (width, height) = (image.width, image.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { bytes in
            guard
                let context = CGContext(
                    data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn, width * height > 0 else { return nil }
        var counts = [Int](repeating: 0, count: 3 * Self.steps)
        pixels.withUnsafeBufferPointer { pixels in
            for start in stride(from: 0, to: pixels.count, by: 4) {
                for color in 0..<3 {
                    counts[color * Self.steps + Int(pixels[start + color]) * Self.steps / 256] += 1
                }
            }
        }
        // Pure black and white fill whole letterboxes, and would press everything else flat.
        let most = (0..<3).flatMap { counts[($0 * Self.steps + 1)..<(($0 + 1) * Self.steps - 1)] }.max() ?? 0
        let whole = Double(most > 0 ? most : counts.max() ?? 1)
        func part(_ color: Int) -> [Double] {
            counts[(color * Self.steps)..<((color + 1) * Self.steps)].map { min(1, Double($0) / whole) }
        }
        (red, green, blue) = (part(0), part(1), part(2))
        let third = Self.steps / 3
        shares = [0..<third, third..<Self.steps - third, Self.steps - third..<Self.steps].map { range in
            let sum = (0..<3).reduce(0) { sum, color in
                sum + range.reduce(0) { $0 + counts[color * Self.steps + $1] }
            }
            return Double(sum) / Double(3 * width * height)
        }
    }

    /// Where most of the picture is, for whoever can't see the curves.
    var words: String {
        zip(shares, ["dark", "medium", "bright"]).map { "\(Wording.percent($0 * 100)) \($1)" }.joined(
            separator: ", ")
    }
}

struct HistogramView: View {
    let key: Pictures.Key
    @State private var histogram: Histogram?

    var body: some View {
        Canvas { context, size in
            guard let histogram else { return }
            context.blendMode = .plusLighter
            for (values, color) in [
                (histogram.red, Color.hex(0xb0403c)), (histogram.green, Color.hex(0x3f8a4a)),
                (histogram.blue, Color.hex(0x3f62b8)),
            ] {
                let path = Path { path in
                    path.move(to: CGPoint(x: 0, y: size.height))
                    for (index, value) in values.enumerated() {
                        path.addLine(
                            to: CGPoint(
                                x: Double(index) / Double(values.count - 1) * size.width,
                                y: size.height * (1 - 0.94 * value)))
                    }
                    path.addLine(to: CGPoint(x: size.width, y: size.height))
                    path.closeSubpath()
                }
                context.fill(path, with: .color(color))
            }
        }
        .frame(height: 78)
        .background(Color.hex(0x111111))
        .task(id: key) {
            let picture = await Pictures.shared.picture(key)
            let new = await Task.detached { picture.flatMap { Histogram($0.image) } }.value
            if !Task.isCancelled { histogram = new }
        }
        .accessibilityElement()
        .accessibilityLabel("Histogram")
        .accessibilityValue(histogram?.words ?? "Not read yet")
    }
}
