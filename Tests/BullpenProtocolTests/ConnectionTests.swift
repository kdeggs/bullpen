import BullpenCore
import Darwin
import Foundation
import Testing

@testable import BullpenProtocol

@Suite("Talking over the socket", .timeLimit(.minutes(1)))
struct ConnectionTests {
    /// Short, because the path of a socket has little room.
    private let folder = URL(filePath: "/tmp/bullpen-\(UInt32.random(in: 0 ... .max))")
    private var path: String { folder.appending(path: "s").path }

    init() throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    private func remove() { try? FileManager.default.removeItem(at: folder) }

    /// A service that knows the jobs 1 to 100. It answers in any order, and never about job 13.
    private func serve(_ listener: Listener) -> Task<Void, Never> {
        Task {
            for await connection in listener.connections {
                Task {
                    do {
                        for try await line in connection.lines {
                            Task { await reply(to: line, over: connection) }
                        }
                    } catch { Issue.record(error) }
                }
            }
        }
    }

    private func reply(to line: Data, over connection: Connection) async {
        guard let id = Wire.id(of: line), let ask = try? Wire.ask(ShowAsk.self, from: line),
            ask.job.number != 13
        else { return }
        try? await Task.sleep(for: .microseconds(Int.random(in: 0..<2000)))
        let report = JobReport(
            job: ask.job, name: "shot \(ask.job)", state: .waiting, submittedBy: "Script",
            addedAt: Date(timeIntervalSince1970: 0), command: ["render"])
        let problem = Problem(.noSuchJob, "There is no job \(ask.job)")
        do {
            let isKnown = ask.job.number <= 100
            try await connection.send(
                isKnown ? Wire.line(answering: id, with: report) : Wire.line(refusing: id, because: problem))
        } catch { Issue.record(error) }
    }

    @Test("Every question gets its own answer, however many are open at once")
    func manyAtOnce() async throws {
        defer { remove() }
        let listener = try Listener(path)
        let service = serve(listener)
        defer { service.cancel() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                let client = try Client(path: path)
                for number in 1...100 where number != 13 {
                    group.addTask {
                        let report = try await client.ask(ShowAsk(job: JobID(number)))
                        #expect(report.name == "shot \(number)")
                    }
                }
            }
            try await group.waitForAll()
        }
        let client = try Client(path: path)
        await #expect(throws: Problem(.noSuchJob, "There is no job 101")) {
            try await client.ask(ShowAsk(job: JobID(101)))
        }
        #expect(client.serviceVersion == .current, "a refusal says it as well")
        listener.close()
    }

    @Test("A question ends when the service goes away before it answers")
    func serviceGoesAway() async throws {
        defer { remove() }
        let listener = try Listener(path)
        var connections = listener.connections.makeAsyncIterator()
        let client = try Client(path: path)
        let asking = Task { try await client.ask(ShowAsk(job: JobID(13))) }
        let connection = try #require(await connections.next())
        for try await _ in connection.lines { break }
        await #expect(throws: Client.Unreachable.notRunning) { try await asking.value }
        await #expect(throws: Client.Unreachable.notRunning) { try await client.ask(StatusAsk()) }
        listener.close()
    }

    @Test("Without a service, and without permission, a client says which it is")
    func unreachable() throws {
        defer { remove() }
        #expect(throws: Client.Unreachable.notRunning) { try Client(path: path) }
        let listener = try Listener(path)
        #expect(chmod(path, 0) == 0)
        #expect(throws: Client.Unreachable.notAllowed) { try Client(path: path) }
        listener.close()
        #expect(throws: Client.Unreachable.notRunning) { try Client(path: path) }
        #expect(throws: Listener.Failure.pathTooLong("/" + String(repeating: "a", count: 104))) {
            try Listener("/" + String(repeating: "a", count: 104))
        }
    }

    @Test("Only the owner can open the socket, and one that was left behind is replaced")
    func ownerOnly() throws {
        defer { remove() }
        // Nobody closes this one, as after a crash.
        let old = try Listener(path)
        let new = try Listener(path)
        var info = stat()
        #expect(lstat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        let connection = Connection(try openSocket())
        #expect(connection.peer == .init(user: geteuid(), process: getpid()))
        // Closing the old one doesn't take the new one's name.
        old.close()
        #expect(lstat(path, &info) == 0)
        new.close()
        #expect(lstat(path, &info) != 0)
    }

    @Test("A file with the name of the socket is left alone")
    func fileInTheWay() throws {
        defer { remove() }
        try Data("mine".utf8).write(to: URL(filePath: path))
        #expect(throws: Listener.Failure.inTheWay(path)) { try Listener(path) }
        #expect(try Data(contentsOf: URL(filePath: path)) == Data("mine".utf8))
    }

    private func openSocket() throws -> Int32 {
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(SocketAddress(path)?.use { connect(file, $0, $1) } == 0)
        return file
    }

    @Test("Lines arrive whole, however they were cut up on the way")
    func pieces() async throws {
        defer { remove() }
        let listener = try Listener(path)
        var connections = listener.connections.makeAsyncIterator()
        let file = try openSocket()
        let connection = try #require(await connections.next())
        for piece in ["on", "e\ntwo\n\nth", "ree\nno end"] {
            _ = piece.withCString { write(file, $0, strlen($0)) }
            try await Task.sleep(for: .milliseconds(20))
        }
        close(file)
        var lines: [String] = []
        for try await line in connection.lines { lines.append(String(decoding: line, as: UTF8.self)) }
        #expect(lines == ["one", "two", "three"])
        listener.close()
    }

    @Test("A line without an end is refused before it fills the memory")
    func endless() async throws {
        defer { remove() }
        let listener = try Listener(path)
        var connections = listener.connections.makeAsyncIterator()
        let sender = Connection(try openSocket())
        let connection = try #require(await connections.next())
        Task { try? await sender.send(Data(repeating: 7, count: Wire.longestLine + 100_000)) }
        await #expect(throws: Connection.Failure.lineTooLong) { for try await _ in connection.lines {} }
        listener.close()
    }

    @Test("A client that stops reading is dropped after a while instead of blocking the service")
    func notReading() async throws {
        defer { remove() }
        let listener = try Listener(path)
        let file = try openSocket()
        defer { close(file) }
        // The other end of a pair, so that its patience can be short.
        var pair: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { close(pair[1]) }
        let connection = Connection(pair[0], patience: .milliseconds(200))
        let began = ContinuousClock.now
        await #expect(throws: Connection.Failure.closed) {
            for _ in 0..<100 { try await connection.send(Data(repeating: 7, count: 100_000)) }
        }
        #expect(ContinuousClock.now - began < .seconds(5))
        listener.close()
    }

    @Test("Lines that nobody reads yet wait outside, and none gets lost")
    func readsOnlyALittleAhead() async throws {
        defer { remove() }
        let listener = try Listener(path)
        var connections = listener.connections.makeAsyncIterator()
        let sender = Connection(try openSocket())
        let connection = try #require(await connections.next())
        let sent = Counted()
        let sending = Task {
            for number in 0..<60 {
                try await sender.send(Data("\(number) ".utf8) + Data(repeating: 65, count: 1 << 20))
                sent.add()
            }
        }
        var lines = connection.lines.makeAsyncIterator()
        let first = try await lines.next()
        #expect(first?.starts(with: Data("0 ".utf8)) == true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(sent.count < 20, "the rest must not pile up in the service")
        for number in 1..<60 {
            let line = try await lines.next()
            #expect(line?.starts(with: Data("\(number) ".utf8)) == true)
        }
        try await sending.value
        listener.close()
    }

    @Test("Whoever stops reading halfway leaves nothing behind")
    func leavesHalfway() async throws {
        defer { remove() }
        let listener = try Listener(path)
        var connections = listener.connections.makeAsyncIterator()
        for lines in [0, 1, 5, 8, 9, 40] {
            let sender = Connection(try openSocket())
            var connection = await connections.next()
            let sending = Task { for _ in 0..<40 { try await sender.send(Data("line".utf8)) } }
            if lines > 0 {
                var read = 0
                for try await _ in try #require(connection).lines {
                    read += 1
                    if read == lines { break }
                }
            }
            connection = nil
            sender.close()
            _ = try? await sending.value
        }
        listener.close()
    }

    private final class Counted: @unchecked Sendable {
        private let lock = NSLock()
        private var number = 0
        var count: Int { lock.withLock { number } }
        func add() { lock.withLock { number += 1 } }
    }
}
