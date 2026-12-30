import BullpenCore
import BullpenProtocol
import SwiftUI

enum Overlay: String, CaseIterable {
    case off, basic, full
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// The newest finished frame of a job, with facts on top if wanted.
struct FrameView: View {
    let job: JobReport
    /// Another frame than the newest one.
    var chosen: JobReport.LatestFrame?
    let overlay: Overlay
    let hasGrid: Bool
    @State private var picture: (job: JobID, frame: Int, picture: Pictures.Picture)?
    /// The file that couldn't be read.
    @State private var unreadable: Pictures.Key?
    @Environment(\.palette) private var palette

    private var key: Pictures.Key? {
        shownFrame.flatMap { frame in
            frame.file.map { .init(path: $0, at: frame.at, side: 2400, look: frame.look ?? job.look) }
        }
    }
    private var shownFrame: JobReport.LatestFrame? { chosen ?? job.latestFrame }
    private var shape: Double {
        if let known { return Double(known.picture.width) / Double(max(1, known.picture.height)) }
        if let width = job.width, let height = job.height, width > 0, height > 0 {
            return Double(width) / Double(height)
        }
        return 16.0 / 9
    }

    var body: some View {
        ZStack {
            Color.hex(0x101111)
            if let known {
                Image(decorative: known.picture.image, scale: 1).resizable().scaledToFit().transition(
                    .opacity)
            } else if isLoading {
                AfterAMoment { WarmingUp(words: placeholder) }
            } else {
                VStack(spacing: 10) {
                    AppIcon(path: AppIcon.path(of: job.program), size: 40)
                    Text(placeholder).foregroundStyle(Color.hex(0xc9cecb))
                }
            }
            if hasGrid, known != nil {
                Thirds().stroke(.white.opacity(0.7), lineWidth: 1).accessibilityHidden(true)
            }
        }
        .animation(.easeOut(duration: 0.18), value: known != nil)
        .aspectRatio(shape, contentMode: .fit)
        .overlay { if let known, overlay != .off { facts(known) } }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(known.map { "Frame \($0.frame) of \(job.name)" } ?? placeholder)
        .task(id: key) {
            guard let key, let frame = shownFrame?.frame else { return }
            let new = await Pictures.shared.picture(key)
            // Another one may be on screen by now, and this one came too late.
            guard !Task.isCancelled else { return }
            if let new { picture = (job.job, frame, new) }
            unreadable = new == nil ? key : nil
        }
    }

    private var known: (frame: Int, picture: Pictures.Picture)? {
        if let chosen {
            // A frame that somebody chose is that one or none. The small one from the strip can stand in for a moment.
            guard let key, key != unreadable else { return nil }
            if let picture, picture.job == job.job, picture.frame == chosen.frame {
                return (chosen.frame, picture.picture)
            }
            var small = key
            small.side = StripFrame.side
            return (Pictures.shared.known(key) ?? Pictures.shared.known(small)).map { (chosen.frame, $0) }
        }
        // While the next one loads, the frame before stays.
        if let picture, picture.job == job.job { return (picture.frame, picture.picture) }
        return key.flatMap(Pictures.shared.known).flatMap { picture in
            shownFrame.map { ($0.frame, picture) }
        }
    }

    private var isLoading: Bool { key != nil && key != unreadable }
    private var placeholder: String {
        if let chosen {
            if chosen.file == nil { return "No image available for frame \(chosen.frame)" }
            return key == unreadable
                ? "Can't open frame \(chosen.frame)" : "Frame \(chosen.frame) is loading"
        }
        if isLoading { return "The last frame is loading" }
        if shownFrame?.file != nil { return "The last frame can't be shown" }
        return job.framesTotal == nil ? "This job has no frames to show" : "No finished frames yet"
    }

    // MARK: Facts

    private func facts(_ known: (frame: Int, picture: Pictures.Picture)) -> some View {
        let isNewest = known.frame == shownFrame?.frame
        return ZStack {
            if overlay == .full {
                GeometryReader { place in
                    // Where older screens may cut off the picture, and where titles are safe.
                    Rectangle().stroke(.white.opacity(0.55))
                        .padding(.horizontal, place.size.width * 0.05).padding(
                            .vertical, place.size.height * 0.05)
                    Rectangle().stroke(.white.opacity(0.45), style: StrokeStyle(dash: [4, 3]))
                        .padding(.horizontal, place.size.width * 0.1).padding(
                            .vertical, place.size.height * 0.1)
                }
            }
            label([job.name, "Frame \(known.frame)"], .topLeading, hasTitle: true)
            label(
                [
                    Wording.size(known.picture.width, known.picture.height),
                    isNewest ? shownFrame?.seconds.map { "Render time \(Words.clock($0))" } : nil,
                ], .topTrailing)
            if overlay == .full {
                let scene = job.details?.scene
                label(
                    [
                        [scene?.engine.map(Reading.engine), scene?.device].compactMap(\.self).joined(
                            separator: ", "),
                        [
                            scene?.samples.map { "\($0) samples" },
                            scene?.noiseThreshold.map { "noise threshold \(Wording.threshold($0))" },
                        ].compactMap(\.self).joined(separator: ", "),
                        [
                            scene?.denoiser, scene?.shutter.map { "motion blur, \(Wording.shutter($0))" },
                        ].compactMap(\.self).joined(separator: ", "),
                    ], .bottomLeading)
                label(
                    [
                        [
                            scene?.bitDepth.map { "\($0)-bit" }, scene?.format.map(Reading.format),
                        ].compactMap(\.self).joined(separator: " ")
                            + (known.picture.bytes.map { ", \(Words.disk(Int64($0)))" } ?? ""),
                        scene?.color, scene?.fps.map { "\(Wording.threshold($0)) fps" },
                    ], .bottomTrailing)
            }
        }
    }

    @ViewBuilder
    private func label(_ lines: [String?], _ place: Alignment, hasTitle: Bool = false) -> some View {
        let lines = lines.compactMap(\.self).filter { !$0.isEmpty }
        if !lines.isEmpty {
            VStack(alignment: place.horizontal, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    Text(line).font(.text(12, hasTitle && index == 0 ? .semibold : .regular))
                }
            }
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Color.hex(0x0c0c0c).opacity(0.74), in: .rect(cornerRadius: 6))
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: place)
        }
    }
}

private struct Thirds: Shape {
    func path(in place: CGRect) -> Path {
        Path { path in
            for part in [1.0 / 3, 2.0 / 3] {
                path.move(to: CGPoint(x: place.width * part, y: 0))
                path.addLine(to: CGPoint(x: place.width * part, y: place.height))
                path.move(to: CGPoint(x: 0, y: place.height * part))
                path.addLine(to: CGPoint(x: place.width, y: place.height * part))
            }
        }
    }
}
