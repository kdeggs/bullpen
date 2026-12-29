import BullpenProtocol
import Foundation
import Synchronization
import Testing

@testable import BullpenSetup

@Suite("Trying a version, and going back to the one before")
struct VersionsTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private var home: BullpenHome { .init(environment: ["BULLPEN_HOME": root.appending(path: "home").path]) }

    private func write(_ path: String, _ text: String?) throws {
        let file = root.appending(path: path)
        guard let text else { return try FileManager.default.removeItem(at: file) }
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        chmod(file.path, 0o755)
    }
    private func text(_ path: String) -> String? {
        try? String(contentsOf: root.appending(path: path), encoding: .utf8)
    }
    private func queue() -> [String?] { Versions.queueFiles.map { text("home/\($0)") } }
    private var running: String? { text("home/service/program/bullpend") }

    /// Puts a version where `make install` would, over the one before.
    private func build(_ name: String) throws -> String {
        try write("built/bullpend", name)
        try write("built/macmon", "for \(name)")
        return root.appending(path: "built/bullpend").path
    }
    /// The steps of `ServiceAgent.install` up to the start of the new version.
    private func change(_ versions: Versions, to name: String) throws {
        try versions.stage(try build(name))
        try versions.saveQueue()
        try versions.swap()
    }
    /// What a version does with the queue once it runs.
    private func use(_ text: String) throws {
        try write("home/bullpen.sqlite", text)
        try write("home/bullpen.sqlite-shm", text)
        if self.text("home/bullpen.sqlite-wal") != nil { try write("home/bullpen.sqlite-wal", nil) }
    }
    /// The first version, with a queue.
    private func start() throws -> Versions {
        let versions = Versions(home: home)
        try change(versions, to: "one")
        #expect(versions.isOnTrial && versions.hasProgram)
        try versions.confirm()
        try write("home/bullpen.sqlite", "jobs")
        try write("home/bullpen.sqlite-wal", "more jobs")
        #expect(running == "one" && text("home/service/program/macmon") == "for one")
        return versions
    }
    private let before = ["jobs", "more jobs", nil]

    @Test("The queue comes back exactly as it was, with the version it belongs to")
    func undo() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let versions = try start()
        try change(versions, to: "two")
        #expect(running == "two" && text("home/service/program/macmon") == "for two")
        try use("damaged")
        try versions.undo()
        #expect(running == "one" && queue() == before && !versions.isOnTrial)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.versions.path) == ["program"])
        // There is nothing to go back to any more, so the queue stays as it is.
        try use("newer")
        try versions.undo()
        #expect(queue() == ["newer", nil, "newer"] && running == "one")
    }

    @Test("A version that works stays, and nothing of the one before does")
    func confirm() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let versions = try start()
        try change(versions, to: "two")
        try use("newer")
        #expect(try versions.settle(running: versions.executable))
        try versions.confirm()
        #expect(running == "two" && queue() == ["newer", nil, "newer"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.versions.path) == ["program"])
        #expect(try !versions.settle(running: versions.executable))
    }

    @Test("A first version that doesn't work leaves none behind")
    func first() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let versions = Versions(home: home)
        try write("home/bullpen.sqlite", "from before")
        try change(versions, to: "one")
        try use("damaged")
        try versions.undo()
        #expect(!versions.hasProgram && queue() == ["from before", nil, nil])
    }

    @Test("A queue that can't be copied is no trial, and going back leaves the queue alone")
    func noCopy() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let versions = try start()
        try versions.stage(try build("two"))
        chmod(root.appending(path: "home/bullpen.sqlite-wal").path, 0)
        #expect(throws: (any Error).self) { try versions.saveQueue() }
        chmod(root.appending(path: "home/bullpen.sqlite-wal").path, 0o600)
        #expect(!versions.isOnTrial)
        try versions.undo()
        #expect(running == "one" && queue() == before)
    }

    // MARK: Stopping anywhere

    private struct PowerCut: Error {}

    /// Does something and stops before its `step`th change. Returns whether it got that far.
    private func stop(at step: Int, _ work: (Versions) throws -> Void) throws -> Bool {
        let count = Shared(0)
        var versions = Versions(home: home)
        versions.beforeChange = {
            if count.value.withLock({
                $0 += 1
                return $0 > step
            }) {
                throw PowerCut()
            }
        }
        do { try work(versions) } catch is PowerCut { return true }
        return false
    }

    private enum Next: CaseIterable { case login, install, uninstall }

    /// launchd starts whatever is there. A version that doesn't work damages every queue it gets.
    private func login(_ place: Comment) throws {
        let versions = Versions(home: home)
        guard versions.hasProgram else { return }
        if running == "broken" {
            try #require(versions.isOnTrial, "a broken version runs without a copy of the queue: \(place)")
            #expect(try versions.settle(running: versions.executable))
            try use("damaged")
        } else {
            #expect(try !versions.settle(running: versions.executable), place)
            #expect(queue() == before, place)
        }
    }

    @Test(
        "Wherever an install of a broken version and its undoing stop, the queue and a version that works are left"
    )
    func anyStep() throws {
        var step = 0
        var isStopped = true
        while isStopped {
            for next in Next.allCases {
                for hasLogin in [false, true] {
                    defer { try? FileManager.default.removeItem(at: root) }
                    let place = Comment(rawValue: "step \(step), then \(next), after a login: \(hasLogin)")
                    _ = try start()
                    isStopped = try stop(at: step) { versions in
                        try change(versions, to: "broken")
                        try login(place)
                        try versions.undo()
                    }
                    if hasLogin { try login(place) }
                    let versions = Versions(home: home)
                    switch next {
                    case .login:
                        try login(place)
                        try versions.undo()
                    case .uninstall: try versions.undo()
                    case .install:
                        try versions.undo()
                        #expect(running == "one" && queue() == before, place)
                        // The next one doesn't work either, and is undone as well.
                        try change(versions, to: "broken")
                        try login(place)
                        try versions.undo()
                    }
                    #expect(running == "one" && queue() == before, place)
                    #expect(!versions.isUnsettled, place)
                }
            }
            step += 1
        }
        #expect(step > 20, "it stopped at every change")
    }

    @Test("Wherever a first install and its undoing stop, the queue from before it is left, and no service")
    func firstAnyStep() throws {
        for step in 0..<20 {
            for hasLogin in [false, true] {
                defer { try? FileManager.default.removeItem(at: root) }
                try write("home/bullpen.sqlite", "jobs")
                try write("home/bullpen.sqlite-wal", "more jobs")
                _ = try stop(at: step) { versions in
                    try versions.stage(try build("broken"))
                    try versions.saveQueue(isFirst: true)
                    try versions.swap()
                    try login("step \(step)")
                    try versions.undo()
                }
                if hasLogin { try login("step \(step)") }
                let versions = Versions(home: home)
                #expect(!versions.isUnsettled || versions.isFirst)
                try versions.undo()
                #expect(running == nil && queue() == before && !versions.isUnsettled, "step \(step)")
            }
        }
    }

    @Test("Wherever going back stops, it can stop again and still ends well")
    func stopsTwice() throws {
        for first in 0..<40 {
            for second in stride(from: 0, to: 20, by: 3) {
                defer { try? FileManager.default.removeItem(at: root) }
                _ = try start()
                _ = try stop(at: first) { versions in
                    try change(versions, to: "broken")
                    try use("damaged")
                    try versions.undo()
                }
                _ = try stop(at: second) { try $0.undo() }
                try login("steps \(first) and \(second)")
                try Versions(home: home).undo()
                #expect(running == "one" && queue() == before, "steps \(first) and \(second)")
            }
        }
    }

    @Test("Wherever confirming stops, the new version and what it wrote stay")
    func confirmAnyStep() throws {
        for step in 0..<4 {
            defer { try? FileManager.default.removeItem(at: root) }
            let versions = try start()
            try change(versions, to: "two")
            try use("newer")
            _ = try stop(at: step) { try $0.confirm() }
            // It still answers, or starts again, and is confirmed.
            if try versions.settle(running: versions.executable) { try versions.confirm() }
            #expect(running == "two" && queue() == ["newer", nil, "newer"], "step \(step)")
        }
    }
}

private final class Shared: Sendable {
    let value: Mutex<Int>
    init(_ value: Int) { self.value = Mutex(value) }
}
