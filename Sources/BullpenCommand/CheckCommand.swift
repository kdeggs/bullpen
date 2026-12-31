import ArgumentParser
import BullpenCore
import BullpenFrames
import BullpenProtocol
import Foundation

struct CheckCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check", abstract: "Check rendered frames for problems.",
        discussion: """
            Reads every frame of the numbered image sequences in a folder and flags damaged files, wrong sizes, \
            transparent or solid frames, sudden jumps and slow frames. A flag is a hint, so look at the frame before you \
            decide. Nothing is changed, and it also works without the background service.

            It also looks for gaps between the first and the last frame it finds, but it can't know whether frames are \
            missing before or after those.

              bullpen check ~/Renders/opening

            Exit codes: 0 nothing found, 1 flagged or missing frames.
            """)
    @Argument(help: "The folder with the frames.") var folder: String
    @OptionGroup var common: Common

    /// Frames with the same name around their number.
    struct Sequence: Codable, Sendable {
        struct Found: Codable, Sendable {
            var frame: Int
            var file: String
            var flags: [FrameFlag]
        }
        /// Such as `shot_####.png`.
        var name: String
        var frames: FrameSet
        /// Numbers between the first and the last one that aren't there.
        var missing: FrameSet?
        var width: Int?
        var height: Int?
        var bitDepth: Int?
        var format: String?
        var found: [Found]
    }
    struct Report: Codable, Sendable { var sequences: [Sequence] }

    func run() async throws {
        let path = JobOptions.whole(folder, in: FileManager.default.currentDirectoryPath)
        guard let files = WatchCommand.files(in: path) else {
            throw Problem(.notPossibleNow, "\(path.tilde) can't be opened, or isn't a folder")
        }
        guard !files.isEmpty else {
            throw Problem(.notPossibleNow, "There are no frames with a number in \(path.tilde)")
        }
        let report = await Self.check(files.map { ($0.name, $0.frame) }, in: URL(filePath: path))
        if common.json { try printJSON(report) } else { Out.line(Self.text(report, path, .usual())) }
        if report.sequences.contains(where: { !$0.found.isEmpty || $0.missing != nil }) {
            throw Ended(.failed)
        }
    }

    static func check(_ files: [(name: String, frame: Int)], in folder: URL) async -> Report {
        // A damaged file has no size of its own, and the others say what it should be.
        typealias One = (name: String, frame: Int, file: FrameFile?, facts: FrameChecks.Facts)
        let all = await withTaskGroup(of: One.self) { group in
            var (rest, all) = (files[...], [One]())
            func next() {
                guard let (name, frame) = rest.popFirst() else { return }
                group.addTask(priority: .utility) {
                    let url = folder.appending(path: name)
                    var facts = FrameChecks.Facts(frame: frame, seconds: RenderTime.read(url))
                    let file: FrameFile?
                    do throws(FrameProblem) { file = try FrameFile.read(url) } catch {
                        file = nil
                        facts.damage = error.short
                    }
                    if file != nil { facts.look = FrameLook.read(url) }
                    return (name, frame, file, facts)
                }
            }
            // A large frame takes much memory while it is open.
            for _ in 0..<4 { next() }
            while let one = await group.next() {
                all.append(one)
                next()
            }
            return all
        }
        let sequences = Dictionary(grouping: all) { pattern($0.name) }
        return Report(
            sequences: sequences.sorted { $0.key < $1.key }.map { name, frames in
                var frames = frames.sorted { $0.frame < $1.frame }
                frames[0].facts.isFirst = true
                let flags = FrameChecks.flags(frames.map(\.facts))
                let numbers = FrameSet(frames.map(\.frame))
                // Every tenth frame of a shot, for example, is complete as it is.
                let steps = Set(zip(frames.dropFirst(), frames).map { $0.frame - $1.frame })
                let isEven = steps.count == 1 && frames.count > 2
                let missing =
                    isEven
                    ? FrameSet()
                    : FrameSet(ranges: [frames.first!.frame...frames.last!.frame]).subtracting(numbers)
                let usual = frames.first { $0.file != nil && flags[$0.frame] == nil } ?? frames[0]
                return Sequence(
                    name: name, frames: numbers, missing: missing.isEmpty ? nil : missing,
                    width: usual.facts.look?.width ?? usual.file?.size?.width,
                    height: usual.facts.look?.height ?? usual.file?.size?.height,
                    bitDepth: usual.file?.bitsPerChannel,
                    format: usual.file.map { Self.name(of: $0.format) },
                    found: frames.compactMap { one in
                        flags[one.frame].map { .init(frame: one.frame, file: one.name, flags: $0) }
                    })
            })
    }

    private static func pattern(_ name: String) -> String {
        guard let number = name.firstMatch(of: /(\d+)\.[^.]*$/) else { return name }
        return name.replacingCharacters(in: number.1.startIndex..<number.1.endIndex, with: "####")
    }

    private static func name(of format: FrameFile.Format) -> String {
        switch format {
        case .png: "PNG"
        case .jpeg: "JPEG"
        case .tiff: "TIFF"
        case .openEXR: "EXR"
        case .other(let name): name.uppercased()
        }
    }

    static func text(_ report: Report, _ folder: String, _ style: Style) -> String {
        report.sequences.map { one in
            let depth = one.bitDepth.map { "\($0)-bit " } ?? ""
            let size = one.width.flatMap { width in one.height.map { "\(width) × \($0), " } } ?? ""
            let title = report.sequences.count > 1 ? "  \(one.name)" : ""
            var lines = [
                "\(style.bold(Words.count(one.frames.count, "frame")))   "
                    + style.dim("\(size)\(depth)\(one.format ?? "")\(title)")
            ]
            let passed = one.frames.count - one.found.count
            if passed > 0 { lines.append(style.good("\(passed) without flags")) }
            let kinds = Dictionary(grouping: one.found.flatMap(\.flags), by: \.title).mapValues(\.count)
            for found in one.found {
                for flag in found.flags {
                    let isBad = flag.kind == .damaged
                    let title = "\(flag.title)".padded(26)
                    lines.append(
                        "  \(isBad ? style.bad(title) : style.warn(title))\(style.bold("\(found.frame)".padded(7)))"
                            + style.dim(flag.detail ?? ""))
                }
            }
            if kinds.count > 1 || one.found.count > 5 {
                lines.append(
                    "  "
                        + style.dim(
                            kinds.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(
                                separator: ", ")))
            }
            if let missing = one.missing { lines.append("  \(style.dim("Not there".padded(26)))\(missing)") }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}
