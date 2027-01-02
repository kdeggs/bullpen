import AVFoundation
import AppKit
import BullpenCore
import BullpenProtocol
import BullpenVideo
import SwiftUI

/// Makes videos from the frames of a job.
struct ExportScreen: View {
    @Bindable var export: VideoExporting
    let close: () -> Void
    @State private var picture: Pictures.Picture?
    @Environment(\.palette) private var palette

    var body: some View {
        let plan = try? export.plan()
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Export video, \(export.title)").font(.title).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("Back to frames", action: close).buttonStyle(PlainButton()).keyboardShortcut(
                            .cancelAction)
                    }
                    frames(plan)
                    audio(plan)
                    formats(plan)
                    output
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            palette.line.frame(width: 1)
            ScrollView { result(plan).padding(18) }.frame(width: 340)
        }
        .background { Stripes() }
        .task {
            await export.lookAtFrames()
            await export.lookAtDrive()
            await export.lookAtAudio()
            // Frames may still be on their way.
            while (try? await Task.sleep(for: .seconds(5))) != nil {
                if !export.isRunning { await export.lookAtFrames() }
            }
        }
        .task(id: export.pictureKey) {
            if let key = export.pictureKey { picture = await Pictures.shared.picture(key) }
        }
    }

    private func aside(_ title: String, _ aside: String?, @ViewBuilder _ content: () -> some View)
        -> some View
    {
        FormSection(title: title) { content() }
            .overlay(alignment: .topTrailing) {
                if let aside { Text(aside).foregroundStyle(palette.quiet).padding(18) }
            }
    }

    // MARK: What goes in

    private func frames(_ plan: ExportPlan?) -> some View {
        aside("Frames", plan.map { "\(Self.seconds($0.framesSeconds)) at \(export.fps) fps" }) {
            HStack(alignment: .top, spacing: 16) {
                Color.hex(0x101111).aspectRatio(16 / 9, contentMode: .fit).frame(width: 240)
                    .overlay {
                        if let picture {
                            Image(decorative: picture.image, scale: 1).resizable().scaledToFit()
                        }
                    }
                VStack(alignment: .leading, spacing: 12) {
                    FileField(
                        title: "Frames folder", text: $export.folder,
                        kind: .folder("Choose the folder with the frames"))
                    HStack(alignment: .top, spacing: 14) {
                        Field(title: "Frames", text: $export.frames, hint: "All frames")
                        Field(title: "Frame rate", text: $export.fps, hint: "24")
                    }
                    if !export.knowsRate {
                        Text("Bullpen doesn't know the scene's frame rate, so make sure this is right.").font(
                            .small
                        )
                        .foregroundStyle(palette.amber)
                    }
                    if let all = export.sequences, all.count > 1 {
                        HStack {
                            Text("Sequence").foregroundStyle(palette.quiet).accessibilityHidden(true)
                            Choice(
                                title: "Sequence", shown: export.chosen?.name ?? "Choose one",
                                options: all.map {
                                    ($0.name, "\($0.name), \(Words.count($0.files.count, "frame"))")
                                }
                            ) {
                                export.choose($0)
                            }
                        }
                    }
                    if let size = export.frameSize {
                        Text(Wording.size(size.width, size.height) ?? "").foregroundStyle(palette.quiet)
                    } else if export.sequences?.isEmpty == true {
                        Text("No numbered frames in this folder").foregroundStyle(
                            palette.amber)
                    }
                }
            }
            if let missing = plan?.missing, !missing.isEmpty, let plan {
                HStack(spacing: 12) {
                    Light(kind: .look)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(
                            missing.count == 1
                                ? "Frame \(missing[0]) is missing" : "Frames \(FrameSet(missing)) are missing"
                        )
                        .font(.strong)
                        Text("\(plan.wanted.count - missing.count) of \(plan.wanted.count) frames found")
                            .foregroundStyle(palette.quiet)
                        if export.repeatsMissing {
                            Text(Self.held(plan)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Choice(
                        title: "Missing frames",
                        shown: export.repeatsMissing ? "Repeat frames" : "Require all frames",
                        options: [("repeat", "Repeat frames"), ("render", "Require all frames")]
                    ) { export.repeatsMissing = $0 == "repeat" }
                }
                .padding(14)
                .background(palette.amber.opacity(0.12), in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.amber.opacity(0.6)) }
            }
        }
    }

    private func audio(_ plan: ExportPlan?) -> some View {
        aside("Audio", export.audioFacts.map(Self.audio)) {
            HStack(alignment: .bottom, spacing: 16) {
                FileField(
                    title: "Audio file", text: $export.audio, hint: "None",
                    kind: .file("Choose an audio file"))
                if let excess = plan?.audioExcess {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Audio is \(Self.seconds(excess)) longer than the video").foregroundStyle(
                            palette.quiet
                        )
                        .accessibilityHidden(true)
                        Choice(
                            title: "Audio is \(Self.seconds(excess)) longer than the video",
                            shown: export.audioEnd == .trim ? "Trim to video length" : "Hold last frame",
                            options: [("trim", "Trim to video length"), ("hold", "Hold last frame")]
                        ) { export.audioEnd = ExportPlan.AudioEnd(rawValue: $0) ?? .trim }
                    }
                }
            }
            if !export.audio.allSatisfy(\.isWhitespace), export.audioFacts == nil {
                Text("This file has no audio that macOS can read").foregroundStyle(palette.amber)
            }
            if let facts = export.audioFacts, let plan {
                Lengths(plan: plan, facts: facts, levels: export.levels)
            }
        }
    }

    /// What somebody would see in the video in place of the missing frames.
    static func held(_ plan: ExportPlan) -> String {
        let held = plan.repeats
        guard !held.isEmpty else { return "None of the frames in this range are in the folder." }
        guard held.count <= 3 else {
            return
                "\(Words.count(plan.missing.count, "frame")) \(plan.missing.count == 1 ? "is" : "are") missing. Missing frames repeat the previous frame, or the first one at the start of the range."
        }
        let words = held.map { "frame \($0.frame) for \($0.for)" }
        return "The video repeats \(Reading.list(words))."
    }

    static func audio(_ facts: AudioFacts) -> String {
        let channels =
            facts.channels == 1 ? "mono" : facts.channels == 2 ? "stereo" : "\(facts.channels) channels"
        return "\(Wording.threshold(facts.sampleRate / 1000)) kHz, \(channels)"
    }
    static func seconds(_ seconds: Double) -> String {
        "\(seconds.formatted(.number.precision(.fractionLength(1)))) s"
    }

    // MARK: What comes out

    private func formats(_ plan: ExportPlan?) -> some View {
        aside("Formats", "Estimated sizes") {
            VStack(spacing: 0) {
                ForEach($export.lines) { $line in
                    palette.line.frame(height: 1)
                    HStack(spacing: 14) {
                        Switch(title: line.format.title, isOn: line.isOn) { line.isOn = $0 }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(line.format.title).font(.strong)
                            Text(Self.detail(line.format)).font(.small).foregroundStyle(palette.quiet)
                        }
                        Spacer()
                        Choice(
                            title: "Size of \(line.format.title)", shown: line.size.title,
                            options: Self.sizes(export.frameSize).map { ($0.rawValue, $0.title) }
                        ) { line.size = VideoSize.Name(rawValue: $0) ?? .original }
                        Text(
                            plan.flatMap { plan in
                                export.frameSize.map {
                                    "about \(Words.disk(plan.estimatedBytes(.init(line.format, line.size), frames: $0)))"
                                }
                            } ?? ""
                        )
                        .frame(width: 110, alignment: .trailing)
                        .foregroundStyle(line.isOn ? palette.text : palette.quiet)
                    }
                    .padding(.vertical, 9)
                }
            }
        }
    }

    static func detail(_ format: VideoFormat) -> String {
        switch format {
        case .h264: "Most compatible"
        case .hevc: "10-bit color, smaller files"
        case .prores: "For editing"
        }
    }
    /// Never larger than the frames, because that adds nothing.
    static func sizes(_ frames: (width: Int, height: Int)?) -> [VideoSize.Name] {
        guard let frames else { return VideoSize.Name.allCases }
        return VideoSize.Name.allCases.filter {
            $0 == .original || VideoSize($0, frames: frames).height < frames.height
        }
    }

    private var output: some View {
        FormSection(title: "Output") {
            HStack(alignment: .top, spacing: 16) {
                FileField(
                    title: "Output folder", text: $export.target, kind: .folder("Choose where the videos go"))
                VStack(alignment: .leading, spacing: 5) {
                    Field(title: "File name", text: $export.name)
                    Text("Bullpen adds the format, and the size if you choose one").font(.small)
                        .foregroundStyle(palette.quiet)
                }
            }
            HStack {
                Text("Replace videos of the same name").accessibilityHidden(true)
                Spacer()
                Switch(title: "Replace videos of the same name", isOn: export.replaces) {
                    export.replaces = $0
                }
            }
        }
    }

    // MARK: Beside it

    @ViewBuilder private func result(_ plan: ExportPlan?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let typed = export.typed() {
                HStack {
                    Text("Same export in Terminal").font(.strong).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(typed, forType: .string)
                    }
                    .buttonStyle(PlainButton()).accessibilityLabel("Copy export command")
                }
                Text(typed).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(Color.hex(0xededea)).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.hex(0x111111), in: .rect(cornerRadius: 6))
            }
            if !export.made.isEmpty {
                finished
            } else {
                Text("Summary").font(.strong).padding(.top, 8).accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    Row("Duration", plan.map { Self.seconds($0.seconds) })
                    Row("Estimated size", estimate(plan).map { "about \(Words.disk($0))" })
                    Row("Free disk space", export.freeBytes.map(Words.disk))
                    Row("Encoder", "Built into macOS")
                }
            }
            if let free = export.freeBytes, let bytes = estimate(plan), bytes > free, export.made.isEmpty {
                Text("The videos may not fit on this drive").foregroundStyle(palette.amber)
            }
            if let problem = export.problem ?? sentence {
                Text(problem).foregroundStyle(palette.amber).fixedSize(horizontal: false, vertical: true)
            }
            if let done = export.done {
                let count = plan.map { Int(($0.seconds * $0.rate.perSecond).rounded()) } ?? 0
                Seam(part: Double(done) / Double(max(1, count)))
                HStack {
                    Text("\(done) of \(count) frames")
                    Spacer()
                    Button("Cancel") { export.cancel() }.buttonStyle(PlainButton())
                }
            } else {
                let count = export.lines.count { $0.isOn }
                HStack(spacing: 8) {
                    if let first = export.made.first {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting(
                                export.made.map { URL(filePath: $0.file) })
                        }
                        .buttonStyle(PlainButton(isOn: true)).accessibilityHint(first.file)
                    }
                    Button(export.made.isEmpty ? "Export \(Words.count(count, "video"))" : "Export again") {
                        export.start()
                    }
                    .buttonStyle(PlainButton(isOn: export.made.isEmpty)).disabled(count == 0 || plan == nil)
                }
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sentence: String? {
        do { _ = try export.plan() } catch { return VideoExporting.words(error) }
        return nil
    }
    private func estimate(_ plan: ExportPlan?) -> Int64? {
        guard let plan, let size = export.frameSize, !plan.choices.isEmpty else { return nil }
        return plan.choices.reduce(0) { $0 + plan.estimatedBytes($1, frames: size) }
    }

    private var finished: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Export complete").font(.strong).accessibilityAddTraits(.isHeader)
                Spacer()
                Light(kind: .good)
                Text("Verified")
            }
            .padding(.top, 8)
            Text("Bullpen checked the frame count and size of each file.").foregroundStyle(palette.quiet)
                .padding(.bottom, 8)
            ForEach(export.made, id: \.file) { one in
                palette.line.frame(height: 1)
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text((one.file as NSString).lastPathComponent).font(.strong)
                        Text(
                            [
                                one.format.title, Wording.size(one.width, one.height),
                                Words.count(one.frames, "frame"),
                                Self.seconds(one.seconds),
                            ].compactMap(\.self).joined(separator: ", ")
                        )
                        .font(.small).foregroundStyle(palette.quiet)
                    }
                    Spacer()
                    Text(Words.disk(one.bytes)).font(.strong)
                }
                .padding(.vertical, 9)
                .accessibilityElement(children: .combine)
            }
            palette.line.frame(height: 1)
            if !export.repeated.isEmpty { Row("Filled with repeats", "\(FrameSet(export.repeated))") }
            Row("Saved to", Wording.path((export.made[0].file as NSString).deletingLastPathComponent))
        }
    }
}

/// How long the frames and the audio are, one below the other.
private struct Lengths: View {
    let plan: ExportPlan
    let facts: AudioFacts
    let levels: [Float]
    @Environment(\.palette) private var palette

    var body: some View {
        let longest = max(plan.seconds, facts.seconds)
        let ends = min(1, plan.seconds / longest)
        VStack(spacing: 6) {
            line("Video", plan.seconds) {
                GeometryReader { place in
                    Seam(part: plan.framesSeconds / plan.seconds, hasBall: false).frame(
                        width: place.size.width * ends)
                }
            }
            line("Audio", facts.seconds) {
                Canvas { context, size in
                    guard !levels.isEmpty else { return }
                    let width = size.width * facts.seconds / longest / Double(levels.count)
                    for (index, level) in levels.enumerated() {
                        let height = max(2, Double(level) * size.height)
                        let x = Double(index) * width
                        let bar = CGRect(
                            x: x, y: (size.height - height) / 2, width: max(1, width - 1), height: height)
                        context.fill(
                            Path(bar), with: .color(x < size.width * ends ? palette.green : palette.quiet))
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Video \(ExportScreen.seconds(plan.seconds)), audio \(ExportScreen.seconds(facts.seconds))")
    }

    private func line(_ title: String, _ seconds: Double, @ViewBuilder _ content: () -> some View)
        -> some View
    {
        HStack(spacing: 10) {
            Text(title).foregroundStyle(palette.quiet).frame(width: 46, alignment: .leading)
            content().frame(height: 26)
            Text(ExportScreen.seconds(seconds)).frame(width: 60, alignment: .trailing)
        }
    }
}

/// The picture of a player, without controls of its own.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    final class Surface: NSView {
        override func makeBackingLayer() -> CALayer { AVPlayerLayer() }
    }
    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.wantsLayer = true
        (view.layer as? AVPlayerLayer)?.player = player
        (view.layer as? AVPlayerLayer)?.videoGravity = .resizeAspect
        return view
    }
    func updateNSView(_ view: Surface, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
}

/// Play, pause and the place in the shot.
struct PlaybackBar: View {
    let playback: Playback
    /// Of the sequence, which the frames that play may begin after.
    let start: Int?
    let fps: Double?
    @Binding var audio: String
    let toggle: () -> Void
    let close: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Button(playback.isPlaying ? "Pause" : "Play", action: toggle).buttonStyle(PlainButton(isOn: true))
                .disabled(playback.prepared != nil)
            if let prepared = playback.prepared {
                Text("Preparing \(prepared) of \(playback.count) frames").foregroundStyle(
                    palette.quietOnStage)
                ProgressView(value: Double(prepared), total: Double(max(1, playback.count))).frame(
                    maxWidth: 260
                )
                .accessibilityLabel("Preparing")
            } else if playback.isReady {
                SmallSlider(
                    title: "Frame",
                    value: Binding(
                        get: { Double(playback.place) },
                        set: { place in
                            playback.pause()
                            Task { await playback.go(to: Int(place)) }
                        }), range: 0...Double(max(1, playback.count - 1)), spoken: "\(playback.frame)")
                Text(
                    [
                        "Frame \(playback.frame)",
                        FrameList.timecode(playback.frame, from: start, fps: fps),
                        "\(Wording.threshold(playback.perSecond)) fps",
                    ].compactMap(\.self).joined(separator: ", ")
                )
                .monospacedDigit().foregroundStyle(palette.quietOnStage)
            }
            Spacer(minLength: 0)
            Menu(audio.allSatisfy(\.isWhitespace) ? "Audio" : (audio as NSString).lastPathComponent) {
                Button("Choose a file") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.audio, .movie]
                    if panel.runModal() == .OK, let file = panel.url {
                        audio = Wording.path(file.path(percentEncoded: false))
                    }
                }
                if !audio.isEmpty { Button("No audio") { audio = "" } }
            }
            .menuStyle(.button).buttonStyle(PlainLook()).fixedSize()
            .modifier(FocusRing(radius: 8, outset: 3))
            Button("Close playback", action: close).buttonStyle(PlainButton())
        }
    }
}
