import Foundation
import Synchronization
import Testing

@testable import BullpenFrames

/// Stands for the program being killed: nothing after it runs.
private struct Killed: Error {}

/// Counts steps and stops the work before a chosen one.
private final class Killer: Sendable {
    private let state: Mutex<(steps: Int, limit: Int)>

    init(before step: Int) { state = Mutex((0, step)) }

    func step() throws {
        try state.withLock { state in
            // A killed program can't clean up, so every later step fails too.
            if state.steps >= state.limit { throw Killed() }
            state.steps += 1
        }
    }
}

/// The file systems that behave differently.
enum FileSystem: String, CaseIterable, Sendable {
    /// Like APFS.
    case swaps
    /// Like Mac OS Extended.
    case movesExclusively
    /// Like exFAT.
    case onlyRenames

    var abilities: FileMoves.Abilities {
        switch self {
        case .swaps: .all
        case .movesExclusively: .init(exclusive: true, swap: false)
        case .onlyRenames: .init(exclusive: false, swap: false)
        }
    }
}

@Suite("Placing frames")
struct FramePlacerTests {
    let folder: TestFolder
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws { folder = try TestFolder() }

    private static func image(_ width: Int) -> Data {
        SystemImage.data(SystemImage.make(width: width, height: 4, bits: 8), as: "public.png")
    }
    /// One frame with a render pass in a subfolder and a sidecar.
    private static let old = [
        "0001.png": image(5), "depth/0001.png": image(6), "0001.json": Data("old".utf8),
    ]
    private static let new = [
        "0001.png": image(7), "depth/0001.png": image(8), "0001.json": Data("new".utf8),
    ]

    private func placer(
        _ system: FileSystem = .swaps, in output: URL? = nil,
        beforeStep: @escaping @Sendable (String) throws -> Void = { _ in }
    ) -> FramePlacer {
        let moves = FileMoves(allowed: system.abilities, beforeStep: beforeStep, waitsForDisk: false)
        return FramePlacer(output: output ?? folder.url, moves: moves)
    }

    private func stage(_ files: [String: Data], as id: String = "frame-1", in output: TestFolder? = nil)
        throws
    {
        let output = output ?? folder
        _ = try placer(in: output.url).makeStagingFolder(for: id)
        for (name, data) in files { try output.write(data, ".bullpen/staging/\(id)/\(name)") }
    }

    /// What a person sees in the output folder.
    private func visible(_ folder: TestFolder) throws -> [String: Data] {
        try folder.contents().filter { !$0.key.hasPrefix(".bullpen") }
    }

    /// What is kept in `.bullpen`, apart from the records and the lock.
    private func hidden(_ part: String, _ folder: TestFolder) throws -> [String: Data] {
        try folder.contents().filter {
            $0.key.hasPrefix(".bullpen/\(part)/") && !$0.key.hasSuffix(".record.json")
        }
    }

    // MARK: Without a crash

    @Test("A frame moves into place with all its files", arguments: FileSystem.allCases)
    func newFrame(_ system: FileSystem) throws {
        try stage(Self.new)
        let (placed, checks) = try placer(system).place("frame-1", now: now)
        #expect(try visible(folder) == Self.new)
        #expect(Set(placed.files) == Set(Self.new.keys))
        #expect(placed.replaced == nil)
        #expect(checks["0001.png"]?.proof == .checksums)
        #expect(checks["0001.json"]?.proof == FrameFile.Proof.none)
        #expect(try hidden("staging", folder).isEmpty && hidden("replaced", folder).isEmpty)
        #expect(try hidden("moving", folder).isEmpty)
    }

    @Test("An existing frame stays unless someone asked to replace it", arguments: FileSystem.allCases)
    func refuses(_ system: FileSystem) throws {
        let taken = ["0001.json": Data("mine".utf8)]
        try folder.write(taken["0001.json"]!, "0001.json")
        try stage(Self.new)
        #expect(throws: PlacementProblem.exists(["0001.json"])) {
            try placer(system).place("frame-1", now: now)
        }
        #expect(try visible(folder) == taken)
        #expect(try hidden("staging", folder).count == 3)
    }

    @Test("A replaced frame is kept, listed and can be put back", arguments: FileSystem.allCases)
    func replaceAndRestore(_ system: FileSystem) throws {
        // The new frame has a pass that the old one doesn't have.
        let old = Self.old.filter { $0.key != "depth/0001.png" }
        for (name, data) in old { try folder.write(data, name) }
        try stage(Self.new)
        let placed = try placer(system).place("frame-1", replacing: true, now: now).placed
        #expect(try visible(folder) == Self.new)
        let replaced = try #require(placed.replaced)
        #expect(Set(replaced.files) == Set(old.keys))
        #expect(replaced.byteCount == Int64(old.values.reduce(0) { $0 + $1.count }))
        #expect(try ReplacedFrames.all(in: folder.url) == [replaced])

        let restored = try placer(system).restore(replaced, now: now)
        #expect(try visible(folder) == old)
        // The restored frame made the newer one replaceable in turn.
        let second = try #require(restored.replaced)
        #expect(try ReplacedFrames.all(in: folder.url) == [second])
        _ = try placer(system).restore(second, now: now)
        #expect(try visible(folder) == Self.new)
    }

    @Test("Replacing works when there is nothing to replace")
    func replaceNothing() throws {
        try stage(Self.new)
        #expect(try placer().place("frame-1", replacing: true, now: now).placed.replaced == nil)
        #expect(try visible(folder) == Self.new)
        #expect(try ReplacedFrames.all(in: folder.url).isEmpty)
    }

    @Test("A file that is incomplete never reaches the output folder, and neither does the rest of its frame")
    func cutShort() throws {
        for (name, data) in Self.old { try folder.write(data, name) }
        var files = Self.new
        files["depth/0001.png"]!.removeLast(10)
        try stage(files)
        let problem = PlacementProblem.notWhole(FrameProblem(file: "0001.png", kind: .cutShort))
        #expect(throws: problem) { try placer().place("frame-1", replacing: true, now: now) }
        #expect(try visible(folder) == Self.old)
    }

    @Test("A frame of the wrong size is refused")
    func wrongSize() throws {
        try stage(["0001.png": Self.image(5)])
        let expected = PixelSize(width: 9, height: 4)
        let found = PixelSize(width: 5, height: 4)
        let problem = FrameProblem(file: "0001.png", kind: .wrongSize(found: found, expected: expected))
        #expect(throws: PlacementProblem.notWhole(problem)) {
            try placer().place("frame-1", size: expected, now: now)
        }
        _ = try placer().place("frame-1", size: found, now: now)
    }

    @Test("Nothing staged, unusable names and links are refused")
    func badInput() throws {
        _ = try placer().makeStagingFolder(for: "empty")
        #expect(throws: PlacementProblem.nothingStaged("empty")) { try placer().place("empty", now: now) }
        for name in ["", ".", "..", "../up", "a/b", ".hidden", String(repeating: "a", count: 151)] {
            #expect(throws: PlacementProblem.badName(name)) { try placer().makeStagingFolder(for: name) }
            #expect(throws: PlacementProblem.badName(name)) { try placer().place(name, now: now) }
        }
        try stage(["real.png": Self.image(5)])
        try FileManager.default.createSymbolicLink(
            at: folder.url.appending(path: ".bullpen/staging/frame-1/link.png"),
            withDestinationURL: folder.url.appending(path: ".bullpen/staging/frame-1/real.png"))
        #expect(throws: PlacementProblem.inTheWay("link.png")) { try placer().place("frame-1", now: now) }
    }

    @Test("A staged file can't end up in the hidden folder")
    func hiddenTarget() throws {
        try stage([".bullpen/replaced/0001.png": Self.image(5)])
        #expect(throws: PlacementProblem.badName(".bullpen/replaced/0001.png")) {
            try placer().place("frame-1", now: now)
        }
    }

    @Test("A folder with the name of a frame is never replaced")
    func folderInTheWay() throws {
        try folder.write(Data("inside".utf8), "0001.png/file")
        try stage(["0001.png": Self.image(5)])
        #expect(throws: PlacementProblem.inTheWay("0001.png")) {
            try placer().place("frame-1", replacing: true, now: now)
        }
        #expect(try visible(folder) == ["0001.png/file": Data("inside".utf8)])
    }

    @Test("A linked .bullpen folder is refused, because files outside could be moved or deleted")
    func linkedHiddenFolder() throws {
        let other = try TestFolder()
        try FileManager.default.createSymbolicLink(
            at: folder.url.appending(path: ".bullpen"), withDestinationURL: other.url)
        #expect(throws: PlacementProblem.inTheWay(".bullpen")) {
            try placer().makeStagingFolder(for: "frame-1")
        }
        #expect(throws: PlacementProblem.inTheWay(".bullpen")) { try placer().recover() }
    }

    @Test("Many frames can be placed at once")
    func together() async throws {
        for index in 0..<20 { try stage(["\(index).png": Self.image(5)], as: "frame-\(index)") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask { [self] in _ = try placer().place("frame-\(index)", now: now) }
            }
            try await group.waitForAll()
        }
        #expect(try visible(folder).count == 20)
    }

    // MARK: Another program in the way

    @Test(
        "A file that appears during the move is kept, and the frame goes back as a whole",
        arguments: FileSystem.allCases)
    func appearsMeanwhile(_ system: FileSystem) throws {
        let theirs = Data("theirs".utf8)
        let output = folder
        try stage(Self.new)
        // The files move in the order of their names, so two are in place by then.
        let intruding = placer(system) { step in
            let target = output.url.appending(path: "depth/0001.png")
            if step == "move 0001.png into depth", !FileManager.default.fileExists(atPath: target.path) {
                try theirs.write(to: target)
            }
        }
        #expect(throws: PlacementProblem.exists(["depth/0001.png"])) {
            try intruding.place("frame-1", now: now)
        }
        #expect(try visible(folder) == ["depth/0001.png": theirs])
        #expect(try hidden("staging", folder).count == 3)
        #expect(try hidden("moving", folder).isEmpty)
    }

    // MARK: Crashes

    enum Move: String, CaseIterable, Sendable { case new, replacing, partlyReplacing, restoring }

    /// Prepares a folder and returns the frame before and after the move, and the move itself.
    private func prepare(
        _ move: Move, _ system: FileSystem, in output: TestFolder
    ) throws -> (before: [String: Data], after: [String: Data], run: (FramePlacer) throws -> Void) {
        let now = now
        switch move {
        case .new:
            try stage(Self.new, in: output)
            return ([:], Self.new, { _ = try $0.place("frame-1", now: now) })
        case .replacing, .partlyReplacing:
            let old = move == .replacing ? Self.old : Self.old.filter { $0.key == "0001.png" }
            for (name, data) in old { try output.write(data, name) }
            try stage(Self.new, in: output)
            return (old, Self.new, { _ = try $0.place("frame-1", replacing: true, now: now) })
        case .restoring:
            for (name, data) in Self.old { try output.write(data, name) }
            try stage(Self.new, in: output)
            let placed = try placer(system, in: output.url).place("frame-1", replacing: true, now: now).placed
            let replaced = try #require(placed.replaced)
            return (Self.new, Self.old, { _ = try $0.restore(replaced, now: now) })
        }
    }

    @Test(
        "Killed between any two steps, a move loses no frame and can be finished",
        arguments: Move.allCases, FileSystem.allCases)
    func killed(_ move: Move, _ system: FileSystem) throws {
        var step = 0
        var isFinished = false
        var outcomes: Set<Bool> = []
        while !isFinished {
            let output = try TestFolder()
            let (before, after, run) = try prepare(move, system, in: output)
            let killer = Killer(before: step)
            do {
                try run(placer(system, in: output.url) { _ in try killer.step() })
                isFinished = true
            } catch is Killed {}

            // Right after the crash, without any repair.
            let everything = Set(try output.contents().values)
            let seen = try visible(output)
            for (name, data) in before {
                #expect(everything.contains(data), "step \(step): the frame that was there is gone")
                if system == .swaps {
                    #expect(
                        seen[name] == data || seen[name] == after[name],
                        "step \(step): \(name) isn't in place")
                }
            }
            for (name, data) in after {
                #expect(everything.contains(data), "step \(step): new \(name) is gone")
            }
            for (name, data) in seen where system != .onlyRenames || !data.isEmpty {
                #expect(data == before[name] || data == after[name], "step \(step): \(name) is damaged")
            }

            // The crash can hit the repair too.
            let second = Killer(before: step % 7 * 3)
            do { _ = try placer(system, in: output.url) { _ in try second.step() }.recover() } catch is Killed
            {}
            let repair = try placer(system, in: output.url).recover()
            #expect(repair.unfinished.isEmpty && repair.refused.isEmpty && repair.missing.isEmpty)

            let final = try visible(output)
            let isMoved = final == after
            outcomes.insert(isMoved)
            #expect(isMoved || final == before, "step \(step): the frame is in place only in part")
            if isMoved, !before.isEmpty {
                let kept = try ReplacedFrames.all(in: output.url).flatMap { replaced in
                    try replaced.files.map {
                        try Data(
                            contentsOf: output.url.appending(path: ".bullpen/replaced/\(replaced.name)/\($0)")
                        )
                    }
                }
                #expect(Set(kept) == Set(before.values), "step \(step): the old frame isn't kept")
            }
            #expect(try hidden("moving", output).isEmpty)
            #expect(try hidden("staging", output).isEmpty)

            let contents = try output.contents()
            #expect(try placer(system, in: output.url).recover() == .init())
            #expect(try output.contents() == contents, "step \(step): a second repair changed something")
            step += 1
        }
        #expect(step > 10)
        #expect(outcomes == [true, false])
    }

    @Test("Killed while a refused frame goes back, nothing is lost", arguments: FileSystem.allCases)
    func killedWhileTakingBack(_ system: FileSystem) throws {
        let theirs = Data("theirs".utf8)
        var step = 0
        var isFinished = false
        while !isFinished {
            let output = try TestFolder()
            try stage(Self.new, in: output)
            let killer = Killer(before: step)
            let url = output.url
            let placer = placer(system, in: url) { step in
                try killer.step()
                let target = url.appending(path: "depth/0001.png")
                if step == "move 0001.png into depth", !FileManager.default.fileExists(atPath: target.path) {
                    try theirs.write(to: target)
                }
            }
            do { _ = try placer.place("frame-1", now: now) } catch is Killed {} catch is PlacementProblem {
                isFinished = true
            }
            let recovery = try self.placer(system, in: url).recover()
            let seen = try visible(output)
            if seen["depth/0001.png"] == theirs {
                #expect(seen.count == 1, "step \(step): a part of the refused frame stayed")
            } else {
                #expect(seen.isEmpty || seen == Self.new)
            }
            if recovery.refused == ["frame-1"] {
                #expect(Set(try hidden("staging", output).values) == Set(Self.new.values))
            }
            step += 1
        }
        #expect(step > 10)
    }

    @Test("Recovery says which frames it finished", arguments: FileSystem.allCases)
    func completed(_ system: FileSystem) throws {
        try folder.write(Data("old".utf8), "0001.json")
        try stage(["0001.json": Data("new".utf8)])
        let stopping = placer(system) { step in if step.hasPrefix("move ") { throw Killed() } }
        #expect(throws: Killed.self) { try stopping.place("frame-1", replacing: true, now: now) }
        let recovery = try placer(system).recover()
        let replaced = try #require(try ReplacedFrames.all(in: folder.url).first)
        #expect(recovery.completed == [.init(id: "frame-1", files: ["0001.json"], replaced: replaced)])
        #expect(try visible(folder) == ["0001.json": Data("new".utf8)])
    }

    @Test("Each step reaches the disk before the next one relies on it")
    func order() throws {
        try folder.write(Data("old".utf8), "a.txt")
        try stage(["a.txt": Data("new".utf8)])
        final class Log: Sendable { let steps = Mutex<[String]>([]) }
        let log = Log()
        _ = try placer { step in log.steps.withLock { $0.append(step) } }
            .place("frame-1", replacing: true, now: now)
        let output = folder.url.lastPathComponent
        let kept = try #require(try ReplacedFrames.all(in: folder.url).first).name
        let expected = [
            "flush a.txt", "flush frame-1", "write the record", "flush frame-1.draft", "rename frame-1.draft",
            "flush moving", "move a.txt into \(kept)", "swap a.txt", "flush \(output)", "flush \(kept)",
            "rename frame-1.json", "flush \(kept)", "flush moving",
        ]
        let found = log.steps.withLock { $0 }.filter(expected.contains)
        #expect(found == expected)
    }

    @Test("Recovery keeps frames that are being rendered and clears the rest")
    func clearsStaging() throws {
        try stage(["0001.png": Self.image(5)], as: "frame-1")
        try stage(["0002.png": Self.image(5)], as: "frame-2")
        let recovery = try placer().recover(clearing: { $0 != "frame-2" })
        #expect(recovery.cleared == ["frame-1"])
        #expect(try hidden("staging", folder).keys.sorted() == [".bullpen/staging/frame-2/0002.png"])
        #expect(try visible(folder).isEmpty)
    }

    @Test("A frame saved in full while nobody was there is found, unless the Mac restarted since")
    func finishedAlone() throws {
        let start = Date().addingTimeInterval(-60)
        try stage(["1.png": Self.image(5)], as: "whole")
        try stage(["2.png": Self.image(5)], as: "interrupted")
        try folder.write(Data(), ".bullpen/staging/whole/.finished")
        #expect(try placer().finished(since: start) == ["whole"])
        #expect(try placer().finished(since: Date().addingTimeInterval(60)) == [])
        #expect(try placer().staged("whole") == ["1.png"])
        #expect(try placer().place("whole", now: now).placed.files == ["1.png"])
        #expect(try visible(folder).keys.sorted() == ["1.png"])
        #expect(try hidden("staging", folder).keys.sorted() == [".bullpen/staging/interrupted/2.png"])
    }

    @Test("A frame is recognized by its contents, before and after it is placed")
    func digest() throws {
        try stage(Self.new)
        let names = Self.new.keys.sorted()
        let digest = try placer().digest("frame-1")
        _ = try placer().place("frame-1", now: now)
        #expect(try FrameDigest.of(names, in: folder.url) == digest)
        try folder.write(Self.image(9), "depth/0001.png")
        #expect(try FrameDigest.of(names, in: folder.url) != digest)
        #expect(throws: FrameProblem.self) { try FrameDigest.of(["gone.png"], in: folder.url) }
    }

    @Test("Recovery leaves a folder alone that Bullpen never used")
    func untouched() throws {
        try folder.write(Data("notes".utf8), "notes.txt")
        #expect(try placer().recover() == .init())
        #expect(try folder.contents().count == 1)
    }

    @Test("Files that belong to an unreadable record are left where they are")
    func unreadableRecord() throws {
        try stage(["0001.png": Self.image(5)])
        for record in ["{", #"{"version": 99}"#] {
            try folder.write(Data(record.utf8), ".bullpen/moving/frame-1.json")
            let recovery = try placer().recover()
            #expect(recovery.unfinished == ["frame-1": .unknownRecord("frame-1.json")])
            #expect(recovery.cleared.isEmpty)
            #expect(try hidden("staging", folder).count == 1)
            #expect(throws: PlacementProblem.interrupted("frame-1")) {
                try placer().place("frame-1", now: now)
            }
            #expect(throws: PlacementProblem.interrupted("frame-1")) {
                try placer().clearStagingFolder(for: "frame-1")
            }
        }
    }

    @Test("A record can't send files outside the output folder")
    func hostileRecord() throws {
        let good = MoveRecord(
            id: "a", date: now, source: "staging/a", keep: "b", files: [.init(name: "c/d.png", inode: 1)],
            canMoveExclusively: true, canSwap: true)
        #expect(good.isUsable)
        for name in ["../x", "/x", "a/../../x", "", "a//b", ".bullpen/x", ".BULLPEN/x"] {
            var record = good
            record.files[0].name = name
            #expect(!record.isUsable, "\(name)")
        }
        for source in ["..", "staging/..", "../staging/a", "staging", "other/a", "staging/a/b"] {
            var record = good
            record.source = source
            #expect(!record.isUsable, "\(source)")
        }
        var record = good
        record.keep = "../../x"
        #expect(!record.isUsable)
    }

    @Test("A frame deleted during a crash is reported, not counted as done")
    func deletedMeanwhile() throws {
        try stage(["0001.png": Self.image(5)])
        let stopping = placer { step in
            if step == "move 0001.png into \(self.folder.url.lastPathComponent)" { throw Killed() }
        }
        #expect(throws: Killed.self) { try stopping.place("frame-1", now: now) }
        try FileManager.default.removeItem(
            at: folder.url.appending(path: ".bullpen/staging/frame-1/0001.png"))
        let recovery = try placer().recover()
        #expect(recovery.missing == ["frame-1"])
        #expect(recovery.completed.isEmpty)
    }

    @Test("The file system is tried, not believed")
    func abilities() throws {
        try #require(try FileMoves().abilities(in: folder.url).exclusive)
        #expect(try folder.contents().isEmpty)
    }

    @Test("Each problem reads as plain text")
    func sentences() {
        #expect(PlacementProblem.exists(["0001.png"]).description == "0001.png already exists. It was kept")
        #expect(
            PlacementProblem.system(file: "0001.png", code: ENOSPC).description
                == "0001.png can't be moved or saved: the drive is full")
    }
}
