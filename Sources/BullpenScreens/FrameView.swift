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
    /// `nil` where it is always shown whole.
    var zoomer: Zoomer?
    /// Whether it may take more room than its shape needs, once it is larger than that.
    var fillsPlace = false
    /// What to say in place of the newest frame, if its file shows another one now.
    var instead: String?
    @State private var picture: (job: JobID, frame: Int, key: Pictures.Key, picture: Pictures.Picture)?
    /// The file that couldn't be read.
    @State private var unreadable: Pictures.Key?
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var scale

    private var key: Pictures.Key? {
        shownFrame.flatMap { frame in
            if chosen == nil, instead != nil { return nil }
            if chosen == nil, job.framesTotal == 1 { return Pictures.only(frame, of: job, side: 2400) }
            return frame.file.map { .init(path: $0, at: frame.at, side: 2400, look: frame.look ?? job.look) }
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
        Fitted(shape: fillsPlace && zoomer?.isFit == false ? nil : shape) { stage }
            .overlay { if let known, overlay != .off { facts(known) } }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(known.map { "Frame \($0.frame) of \(job.name)" } ?? placeholder)
            .accessibilityValue(zoomer?.spoken ?? "")
            .modifier(Zooms(zoomer: zoomer))
            .task(id: key) {
                guard let key, let frame = shownFrame?.frame else { return }
                let new = await Pictures.shared.picture(key)
                // Another one may be on screen by now, and this one came too late.
                guard !Task.isCancelled else { return }
                if let new { picture = (job.job, frame, key, new) }
                unreadable = new == nil ? key : nil
            }
    }

    private var stage: some View {
        ZStack {
            Color.hex(0x101111)
            if let known {
                GeometryReader { place in
                    let (room, zoom) = (
                        Zoom.Room(known.picture, place.size, scale: scale), zoomer?.zoom ?? Zoom()
                    )
                    ZoomedPicture(key: known.key, picture: known.picture, room: room, zoom: zoom)
                        .overlay(alignment: .topLeading) { lines(zoom.rect(in: room)) }
                        .onChange(of: room, initial: true) { zoomer?.take([room]) }
                }
                .transition(.opacity)
            } else if isLoading {
                AfterAMoment { WarmingUp(words: placeholder) }
            } else {
                VStack(spacing: 10) {
                    AppIcon(path: AppIcon.path(of: job.program), size: 40)
                    Text(placeholder).foregroundStyle(Color.hex(0xc9cecb))
                }
            }
        }
        .animation(.easeOut(duration: 0.18), value: known != nil)
    }

    /// They belong to the picture, so they zoom and move with it.
    private func lines(_ rect: CGRect) -> some View {
        ZStack {
            if hasGrid { Thirds().stroke(.white.opacity(0.7), lineWidth: 1) }
            if overlay == .full {
                // Where older screens may cut off the picture, and where titles are safe.
                Rectangle().stroke(.white.opacity(0.55))
                    .padding(.horizontal, rect.width / scale * 0.05)
                    .padding(.vertical, rect.height / scale * 0.05)
                Rectangle().stroke(.white.opacity(0.45), style: StrokeStyle(dash: [4, 3]))
                    .padding(.horizontal, rect.width / scale * 0.1)
                    .padding(.vertical, rect.height / scale * 0.1)
            }
        }
        .frame(width: rect.width / scale, height: rect.height / scale)
        .offset(x: rect.minX / scale, y: rect.minY / scale)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .clipped().accessibilityHidden(true)
    }

    private var known: (frame: Int, key: Pictures.Key, picture: Pictures.Picture)? {
        if let chosen {
            // A frame that somebody chose is that one or none. The small one from the strip can stand in for a moment.
            guard let key, key != unreadable else { return nil }
            if let picture, picture.job == job.job, picture.frame == chosen.frame {
                return (chosen.frame, key, picture.picture)
            }
            var small = key
            small.side = StripFrame.side
            return (Pictures.shared.known(key) ?? Pictures.shared.known(small)).map {
                (chosen.frame, key, $0)
            }
        }
        guard instead == nil else { return nil }
        // While the next one loads, the frame before stays.
        if let picture, picture.job == job.job {
            return (picture.frame, picture.key, picture.picture)
        }
        guard let key, let shownFrame else { return nil }
        return Pictures.shared.known(key).map { (shownFrame.frame, key, $0) }
    }

    private var isLoading: Bool { key != nil && key != unreadable }
    private var placeholder: String {
        if let chosen {
            if chosen.file == nil { return "No image available for frame \(chosen.frame)" }
            return key == unreadable
                ? "Can't open frame \(chosen.frame)" : "Frame \(chosen.frame) is loading"
        }
        if let instead { return instead }
        if isLoading { return "The last frame is loading" }
        if shownFrame?.file != nil {
            return job.framesTotal == 1
                ? "The file was replaced later, or it can't be opened" : "The last frame can't be shown"
        }
        return job.framesTotal == nil && job.awaitsScene != true
            ? "This job has no frames to show" : Wording.noFrames(job)
    }

    // MARK: Facts

    private func facts(_ known: (frame: Int, key: Pictures.Key, picture: Pictures.Picture)) -> some View {
        let isNewest = known.frame == shownFrame?.frame
        return ZStack {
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
            .onPicture()
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: place)
        }
    }
}

extension View {
    /// Words on top of a picture, readable on a bright one and on a dark one.
    func onPicture() -> some View {
        font(.text(12)).foregroundStyle(.white).lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Color.hex(0x0c0c0c).opacity(0.74), in: .rect(cornerRadius: 6))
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
