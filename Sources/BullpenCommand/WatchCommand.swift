import ArgumentParser
import BullpenCore
import BullpenFrames
import BullpenProtocol
import Foundation

struct WatchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "watch", abstract: "Follow a render that is already running.",
        discussion: """
            This only looks at the files in the output folder, so it doesn't affect your render, and it also works \
            without the background service.

              bullpen watch ~/Renders/opening --frames 1-240

            If the folder still has frames from an earlier render, add how long ago this one started:

              bullpen watch ~/Renders/opening --frames 1-240 --since 2h
            """)

    @Argument(help: "The output folder.") var folder: String
    @Option(name: .long, help: "All frames of the render, such as 1-240. This adds progress and time left.")
    var frames: String?
    @Option(name: .long, help: "How long ago the render started, such as 2h. Older frames aren't counted.")
    var since: String?
    @Flag(name: .long, help: "Look once, and return.") var once = false
    @OptionGroup var common: Common

    func run() async throws {
        let path = JobOptions.whole(folder, in: FileManager.default.currentDirectoryPath)
        let wanted = try typed { try frames.map { try JobOptions.frames($0, "--frames") } }
        let style = Style.usual()
        let began = Date()
        let start = try since.map { began - (try seconds($0)) }
        var checks = Checks(of: path, memory: WholeFiles(file: Service.home.wholeFiles))
        var said: [Int: Date]?
        while true {
            guard var files = Self.files(in: path) else {
                throw Problem(.notPossibleNow, "\(path.tilde) can't be opened, or isn't a folder")
            }
            let damaged = checks.takeOut(&files, since: start)
            let report = WatchReport(files, wanted: wanted, damaged: damaged)
            if once || common.json {
                if common.json { try printJSON(report) } else { Out.line(Self.text(report, path, style)) }
                return
            }
            let isFirstLook = said == nil
            if isFirstLook { Out.line(Self.text(report, path, style)) }
            for frame in report.times where said.map({ $0[frame.frame] != frame.saved }) ?? false {
                let time = frame.seconds.map { "  \(Words.clock($0))" } ?? ""
                let left =
                    report.timeLeft.map {
                        style.dim("   \(Reading.timeLeft($0)) left, \(Reading.basis($0.basedOn))")
                    } ?? ""
                Out.line("Frame \(frame.frame)\(time)\(left)")
            }
            said = Dictionary(uniqueKeysWithValues: report.times.map { ($0.frame, $0.saved) })
            if report.framesTotal != nil, report.missing == nil {
                if start == nil, isFirstLook {
                    // They can be from yesterday, so neither a person nor a script should take them for the render that
                    // runs now.
                    let newest = report.newest.map { " The newest is from \(Reading.day($0.saved))." } ?? ""
                    Out.line(
                        "All \(report.framesDone) frames were already there when this started watching.\(newest)"
                    )
                    Out.line(
                        "If a render is replacing them, add how long ago it started:  "
                            + "bullpen watch \(ShowCommand.quoted([folder])) --frames \(frames ?? "") --since 2h"
                    )
                    throw Ended(.failed)
                }
                Out.line(
                    style.good("Completed.")
                        + style.dim(" All \(report.framesDone) frames are present."))
                if start == nil, let oldest = report.times.min(by: { $0.saved < $1.saved }),
                    oldest.saved < began - 12 * 3600
                {
                    Out.line(
                        style.warn("Frame \(oldest.frame) is from \(Reading.day(oldest.saved)).")
                            + " If they're from an earlier render, add how long ago this one started, such as --since 2h."
                    )
                }
                return
            }
            try await Task.sleep(for: .seconds(2))
        }
    }

    /// Reads each file once in full, and again when it was saved again. That also holds between calls.
    struct Checks {
        private let folder: String
        private let memory: WholeFiles
        private let isWhole: (URL) -> Bool
        private var whole: WholeFiles.States
        /// What the next call will find.
        private var kept: WholeFiles.States
        private var keptAt: Date

        init(
            of folder: String, memory: WholeFiles,
            isWhole: @escaping (URL) -> Bool = { (try? FrameFile.read($0)) != nil }
        ) {
            self.folder = folder
            self.memory = memory
            self.isWhole = isWhole
            let known = memory.folders()[folder]
            whole = known?.files ?? [:]
            kept = whole
            keptAt = known?.watched ?? .distantPast
        }

        /// Takes out files that aren't whole, and those from before `start`. Returns the frames that aren't whole.
        ///
        /// - Parameter files: Everything in the folder. What isn't there any more is forgotten.
        mutating func takeOut(_ files: inout [WatchReport.File], since start: Date? = nil, now: Date = Date())
            -> FrameSet?
        {
            let names = Set(files.map(\.name))
            whole = whole.filter { names.contains($0.key) }
            if let start { files.removeAll { $0.saved < start } }
            var damaged: [Int] = []
            var unkept = 0
            files.removeAll { file in
                if whole[file.name] == file.state { return false }
                guard isWhole(URL(filePath: folder).appending(path: file.name)) else {
                    whole[file.name] = nil
                    damaged.append(file.frame)
                    return true
                }
                whole[file.name] = file.state
                unkept += 1
                // Reading a long render over a network takes minutes, and a script may not wait for the end of it.
                if unkept == 50 {
                    memory.keep(whole, of: folder, with: names, now: now)
                    unkept = 0
                }
                return false
            }
            // Once a day is enough to say that somebody still watches the folder.
            if whole != kept || (!whole.isEmpty && now.timeIntervalSince(keptAt) > 24 * 3600) {
                memory.keep(whole, of: folder, with: names, now: now)
                kept = whole
                keptAt = now
            }
            return damaged.isEmpty ? nil : FrameSet(damaged)
        }
    }

    /// Images with a frame number, and when each was saved.
    static func files(in folder: String) -> [WatchReport.File]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        return names.compactMap { name in
            guard !name.hasPrefix("."),
                let match = name.firstMatch(
                    of: /(\d+)\.(?:png|jpe?g|tiff?|exr|webp|bmp|tga|dpx|hdr|cin|jp2)$/.ignoresCase()),
                // A longer number is a date or a name, and no frame.
                let frame = Int(match.1), frame <= FrameSet.frameNumberLimit
            else { return nil }
            var info = stat()
            guard stat(folder + "/" + name, &info) == 0, info.st_size > 0 else { return nil }
            let saved = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
            return .init(
                name: name, frame: frame, saved: Date(timeIntervalSince1970: saved),
                state: WholeFiles.state(of: info))
        }
    }

    static func text(_ report: WatchReport, _ folder: String, _ style: Style) -> String {
        var lines = [style.bold(folder.tilde)]
        func field(_ name: String, _ text: String?) {
            if let text { lines.append("  \(style.dim(name.padded(14)))\(text)") }
        }
        field("Frames", report.framesTotal.map { "\(report.framesDone) of \($0)" } ?? "\(report.framesDone)")
        field("Newest", report.newest.map { "frame \($0.frame), \(Reading.day($0.saved))" })
        field(
            "Time",
            report.secondsPerFrame.map {
                "about \(Words.clock($0)) per frame, from when files were saved"
            })
        field(
            "Time left",
            report.timeLeft.map { "Estimated \(Reading.timeLeft($0)), \(Reading.basis($0.basedOn))" })
        field("Incomplete file", report.damaged.map { "\($0), still being saved, or damaged" })
        if report.framesDone > 0 { field("Missing", report.missing.map { "\($0)" }) }
        return lines.joined(separator: "\n")
    }
}

/// What the files in a folder say about a render.
struct WatchReport: Encodable, Hashable {
    struct File: Hashable {
        var name: String
        var frame: Int
        var saved: Date
        /// Changes when the file does.
        var state: String
    }
    struct Newest: Encodable, Hashable {
        var frame: Int
        var saved: Date
    }
    struct FrameTime: Encodable, Hashable {
        var frame: Int
        var saved: Date
        /// From the frame before it being saved to this one. Missing when nobody can say.
        var seconds: Double?
    }

    var framesDone: Int
    var framesTotal: Int?
    var newest: Newest?
    /// The middle one of the last frames, so a break in the render doesn't count.
    var secondsPerFrame: Double?
    var timeLeft: TimeLeft?
    /// Frames whose files are there and not whole.
    var damaged: FrameSet?
    /// Everything that isn't there in full.
    var missing: FrameSet?
    var times: [FrameTime]

    init(_ files: [File], wanted: FrameSet?, damaged: FrameSet? = nil) {
        self.damaged = damaged
        // A frame can have several files. It is done with the last of them.
        var saved: [Int: Date] = [:]
        for file in files where wanted?.contains(file.frame) ?? true {
            saved[file.frame] = max(saved[file.frame] ?? .distantPast, file.saved)
        }
        let ordered = saved.sorted { ($0.value, $0.key) < ($1.value, $1.key) }
        times = ordered.enumerated().map { index, one in
            FrameTime(
                frame: one.key, saved: one.value,
                seconds: index > 0 ? one.value.timeIntervalSince(ordered[index - 1].value) : nil)
        }
        framesDone = saved.count
        framesTotal = wanted?.count
        newest = ordered.last.map { Newest(frame: $0.key, saved: $0.value) }
        let recent = times.suffix(15).compactMap(\.seconds).filter { $0 > 0 }.sorted()
        if recent.count >= 3 { secondsPerFrame = recent[recent.count / 2] }
        guard let wanted else { return }
        let left = wanted.subtracting(FrameSet(saved.keys))
        missing = left.isEmpty ? nil : left
        // A frame that came after a break in the render says nothing about how long one takes.
        let usual = secondsPerFrame.map { $0 * 10 } ?? .infinity
        let done = times.compactMap { one in
            one.seconds.flatMap { $0 < usual ? TimeEstimate.Frame(one.frame, seconds: $0) : nil }
        }
        if !left.isEmpty, let estimate = TimeEstimate(done: done, left: left) {
            timeLeft = TimeLeft(
                leastSeconds: estimate.least.rounded(), mostSeconds: estimate.most.rounded(),
                basedOn: .recentFrames)
        }
    }
}
