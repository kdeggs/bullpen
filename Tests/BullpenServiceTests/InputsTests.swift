import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenMac
@testable import BullpenService

/// A whole service whose render programs are small shell scripts.
@Suite("Files that are saved again while their job waits", .timeLimit(.minutes(1)))
struct InputsTests {
    private let home: BullpenHome
    private let store: Store
    private let engine: Engine
    private let listener: Listener
    private let me = Sender(name: "Codex", project: "/projects/one")
    private var folder: URL { home.folder.appending(path: "project") }

    init() throws {
        home = BullpenHome(environment: ["BULLPEN_HOME": "/tmp/bullpen-\(UInt32.random(in: 0 ... .max))"])
        store = try Store(folder: home.folder)
        try FileManager.default.createDirectory(
            at: home.folder.appending(path: "project"), withIntermediateDirectories: true)
        let workshop = try Workshop(home: home, store: store, environment: [:])
        engine = try Engine(store: store, mac: PretendMac()) { try workshop.stage($0) }
        listener = try Listener(home.socket)
        let (engine, store, connections) = (engine, store, listener.connections)
        Task {
            for await connection in connections {
                let caller = connection.peer.flatMap { ProcessTable.identity(of: $0.process) }
                let desk = Desk(
                    engine: engine, store: store, workshop: workshop, station: MacStation(macmon: nil),
                    caller: caller)
                Task { await Desk.serve(connection, at: desk) }
            }
        }
    }

    private func close() async throws {
        for job in try store.queue() { try await engine.cancel(job.id) }
        listener.close()
        try FileManager.default.removeItem(at: home.folder)
    }

    private func path(_ name: String) -> String { folder.appending(path: name).path }

    /// - Parameter age: How long ago it was saved, in seconds.
    private func save(_ name: String, _ text: String, age: Double = 0) throws {
        try Data(text.utf8).write(to: folder.appending(path: name))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755, .modificationDate: Date(timeIntervalSinceNow: -age)],
            ofItemAtPath: path(name))
    }

    /// On hold, so that a test decides when it starts.
    private func ask(_ command: [String], inputs: [InputFile]?) -> AddAsk {
        var ask = AddAsk(
            command: command, directory: folder.path, environment: ["PATH": "/bin:/usr/bin"], sender: me)
        (ask.placement, ask.memoryBytes, ask.inputs) = (.byHand(.hold), 1 << 20, inputs)
        return ask
    }

    private func finish(_ id: JobID, _ client: Client) async throws -> JobReport {
        _ = try await client.ask(PriorityAsk(job: id, placement: .automatic, sender: me))
        try await waitUntil("job \(id) ended") { try store.job(id)?.state.hasEnded == true }
        return try await client.ask(ShowAsk(job: id))
    }

    private func changes(in id: JobID) throws -> [String] {
        try store.events(of: id, after: 0).filter { $0.kind == .changed }.map(\.text)
    }

    enum Way: CaseIterable { case command, frames, blender }

    @Test("Every way of starting a job notices it once, and the job runs", arguments: Way.allCases)
    func noticed(_ way: Way) async throws {
        try await engine.set("retries", to: "0")
        try save("look.sh", "#!/bin/sh\necho old > \"$1/$2\"\n", age: 600)
        try save("shot.blend", "old", age: 600)
        // Ends before it has said anything, which is enough to see that it was started.
        try save("blender", "#!/bin/sh\nexit 1\n", age: 600)
        let command =
            switch way {
            case .command: ["./look.sh", folder.path, "ran"]
            case .frames: ["./look.sh", "{into}", "{frame}.txt"]
            case .blender: [path("blender"), "-b", "shot.blend", "-a"]
            }
        var ask = ask(command, inputs: try await Inputs.of(command, in: folder.path))
        if way == .frames {
            (ask.frameCommand, ask.frames) = (command, try FrameSet(parsing: "1-2"))
            ask.folder = path("frames")
        }
        let (client, file) = (try Client(path: home.socket), way == .blender ? "shot.blend" : "look.sh")
        let job = try await client.ask(ask)
        #expect(ask.inputs?.map(\.file) == (way == .blender ? [path("blender")] : []) + [path(file)])
        try await waitUntil("a later second") { Date().timeIntervalSince(job.addedAt) > 1.1 }
        try save(file, way == .blender ? "new" : "#!/bin/sh\necho new > \"$1/$2\"\n")
        #expect(
            try await client.ask(ShowAsk(job: job.job)).details?.filesChanged == nil, "nobody looks yet")

        let end = try await finish(job.job, client)
        #expect(end.details?.filesChanged?.map(\.file) == [path(file)])
        let saved = try #require(end.details?.filesChanged?.first?.savedAt)
        #expect(saved >= end.addedAt && saved <= Date())
        #expect(try changes(in: job.job) == ["\(file) was saved again while the job was waiting"])
        if way == .command {
            #expect(end.state == .finished)
            #expect(try String(contentsOfFile: path("ran"), encoding: .utf8) == "new\n")
        }
        try await close()
    }

    @Test("A file that is gone is named, and one that stayed the same isn't")
    func gone() async throws {
        try save("colors.json", "1", age: 600)
        try save("size.json", "1", age: 600)
        let inputs = try await Inputs.of(
            [], in: folder.path, named: [path("colors.json"), path("size.json")])
        let client = try Client(path: home.socket)
        let job = try await client.ask(ask(["/usr/bin/true"], inputs: inputs))
        try FileManager.default.removeItem(atPath: path("colors.json"))
        let end = try await finish(job.job, client)
        #expect(end.details?.filesChanged == [FileChange(file: path("colors.json"), savedAt: nil)])
        #expect(try changes(in: job.job) == ["colors.json was no longer there when the job started"])
        try await close()
    }

    @Test("A job that is resumed isn't compared with the day it was added")
    func resumed() async throws {
        try await engine.set("retries", to: "0")
        try save("look.sh", "#!/bin/sh\nexit 1\n", age: 600)
        let client = try Client(path: home.socket)
        let job = try await client.ask(
            ask(["./look.sh"], inputs: try await Inputs.of(["./look.sh"], in: folder.path)))
        #expect(try await finish(job.job, client).state == .failed)
        try save("look.sh", "#!/bin/sh\nexit 0\n")
        _ = try await client.ask(ControlAsk(job: job.job, action: .resume, sender: me))
        try await waitUntil("it finished") { try store.job(job.job)?.state == .finished }
        #expect(try await client.ask(ShowAsk(job: job.job)).details?.filesChanged == nil)
        #expect(try changes(in: job.job).isEmpty)
        try await close()
    }

    @Test("A client that names no files gets the job it always got")
    func olderClient() async throws {
        try save("look.sh", "#!/bin/sh\n", age: 600)
        let client = try Client(path: home.socket)
        let job = try await client.ask(ask(["./look.sh"], inputs: nil))
        try save("look.sh", "#!/bin/sh\necho\n")
        let end = try await finish(job.job, client)
        #expect(end.state == .finished && end.details?.filesChanged == nil)
        #expect(try changes(in: job.job).isEmpty)
        try await close()
    }

    @Test("A drive that doesn't answer doesn't hold up the job, and its log says what nobody could check")
    func slowDrive() async throws {
        let scenes = "/tmp/bullpen-\(UUID().uuidString)"
        let inputs = [InputFile(file: scenes + "/shot.blend", bytes: 1, modifiedAt: Date(), inode: 1)]
        let drive = DispatchSemaphore(value: 0)
        defer { drive.signal() }
        _ = await DriveWork.shared.run(
            in: Inputs.place(of: scenes), patience: .milliseconds(1), wait: .init()
        ) { _ in drive.wait() }
        let client = try Client(path: home.socket)
        let job = try await client.ask(ask(["/usr/bin/true"], inputs: inputs))
        let end = try await finish(job.job, client)
        #expect(end.state == .finished && end.details?.filesChanged == nil)
        #expect(
            try changes(in: job.job) == ["Bullpen couldn't check whether shot.blend was saved again"])
        try await close()
    }

    @Test("The caller of a turn says what it found, with the start of its script or with its end")
    func turns() async throws {
        let input = InputFile(file: "/projects/one/look.py", bytes: 1, modifiedAt: Date(), inode: 1)
        let client = try Client(path: home.socket)
        for isWithStart in [true, false] {
            var ask = TurnAsk(command: ["./look.py"], directory: "/projects/one", sender: me)
            ask.inputs = [input]
            let job = try await client.ask(ask).job
            #expect(try await client.ask(TurnWaitAsk(job: job)).mayRun)
            // Only what the job has named counts.
            let found = [
                FileChange(file: input.file, savedAt: Date(timeIntervalSinceNow: 60)),
                FileChange(file: "/projects/two/other.py", savedAt: nil),
            ]
            if isWithStart {
                for _ in 1...2 {
                    _ = try await client.ask(
                        TurnStartedAsk(job: job, process: getpid(), filesChanged: found))
                }
            }
            _ = try await client.ask(TurnEndAsk(job: job, exitCode: 0, filesChanged: found))
            let end = try await client.ask(ShowAsk(job: job))
            #expect(end.details?.filesChanged?.map(\.file) == [input.file])
            #expect(try changes(in: job) == ["look.py was saved again while the job was waiting"])
        }
        try await close()
    }

    @Test("Too many files are refused, and so is one without its whole path")
    func refused() async throws {
        let client = try Client(path: home.socket)
        func input(_ file: String) -> InputFile {
            InputFile(file: file, bytes: 1, modifiedAt: Date(), inode: 1)
        }
        for inputs in [(0...100).map { input("/\($0)") }, [input("look.py")]] {
            let problem = await #expect(throws: Problem.self) {
                try await client.ask(ask(["/usr/bin/true"], inputs: inputs))
            }
            #expect(problem?.code == .badRequest)
            var turn = TurnAsk(command: ["/usr/bin/true"], directory: "/", sender: me)
            turn.inputs = inputs
            await #expect(throws: Problem.self) { try await client.ask(turn) }
        }
        try await close()
    }
}
